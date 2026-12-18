function outputBuffer() {
  const bytes = new Uint8Array(8192);
  let length = 0;
  let truncated = false;
  return {
    write(input) {
      const copy = Math.min(input.byteLength, bytes.length - length);
      bytes.set(input.subarray(0, copy), length);
      length += copy;
      if (copy < input.byteLength) truncated = true;
      return input.byteLength;
    },
    result() {
      const decoder = new TextDecoder();
      const normalized = new TextEncoder().encode(decoder.decode(bytes.subarray(0, length)));
      return {
        text: decoder.decode(normalized.subarray(0, bytes.length), { stream: true }),
        truncated: truncated || normalized.byteLength > bytes.length,
      };
    },
  };
}

function makeVirtualFilesReadOnly(fs) {
  // Python can read the bundled standard library and virtual system files. Runtime data enters via stdin.
  const denied = () => { throw new fs.ErrnoError(30); }; // EROFS in Emscripten libc
  for (const operation of [
    'write', 'allocate', 'ftruncate', 'truncate', 'mknod', 'mkdir', 'unlink', 'rename', 'rmdir', 'symlink',
  ]) {
    const implementation = fs[operation];
    if (operation === 'write') {
      fs.write = function (stream, ...args) {
        if (!['/dev/stdout', '/dev/stderr', '/dev/tty', '/dev/tty1', '/dev/null'].includes(stream.path)) return denied();
        return implementation.call(this, stream, ...args);
      };
    } else {
      fs[operation] = denied;
    }
  }
}

function mountReviewedWheels(python, wheels) {
  if (!Array.isArray(wheels) || wheels.length > 8) throw new TypeError('Invalid reviewed wheels');
  if (wheels.length === 0) return;
  let size = 0;
  const used = new Set();
  const paths = [];
  for (const [name, wheel] of wheels) {
    if (typeof name !== 'string' || !/^[a-z][a-z0-9_-]{0,31}$/u.test(name) || used.has(name) ||
        !(wheel instanceof Uint8Array) || wheel.byteLength < 1 || wheel.byteLength > 128 * 1024) {
      throw new TypeError('Invalid reviewed wheel');
    }
    size += wheel.byteLength;
    if (size > 512 * 1024) throw new TypeError('Reviewed wheels exceed the size limit');
    used.add(name);
    const path = `/tmp/dsh-reviewed-${name}.whl`;
    python.FS.writeFile(path, wheel);
    paths.push(path);
  }
  const globals = python.toPy({ paths });
  try { python.runPython('import sys; sys.path.extend(paths)', { globals }); }
  finally { globals.destroy(); }
}

self.addEventListener('message', async ({ data }) => {
  const send = data.port.postMessage.bind(data.port);
  const stdout = outputBuffer();
  const stderr = outputBuffer();
  try {
    const indexURL = 'https://python-runtime.invalid/';
    const readBlob = self.fetch.bind(self);
    Object.defineProperty(self, 'fetch', {
      configurable: false,
      writable: false,
      value(input, options) {
        const address = input instanceof Request ? input.url : String(input);
        if (address === `${indexURL}pyodide.asm.wasm`) {
          // The upstream loader prefetches this URL before Emscripten starts. Serve only our local bytes.
          return Promise.resolve(new Response(data.wasm, { headers: { 'Content-Type': 'application/wasm' } }));
        }
        if (address === data.stdlib) return readBlob(input, options);
        return Promise.reject(new TypeError('No network access from workspace Python'));
      },
    });
    const { loadPyodide } = await import(data.loader);
    const { default: createModule } = await import(data.module);
    const python = await loadPyodide({
      indexURL,
      stdLibURL: data.stdlib,
      lockFileContents: JSON.parse(data.lock),
      jsglobals: Object.freeze(Object.create(null)),
      stdin: () => null,
      stdout: () => {},
      stderr: () => {},
      createPyodideModule: createModule,
    });
    python.setStdout({ write: stdout.write });
    python.setStderr({ write: stderr.write });
    mountReviewedWheels(python, data.wheels);
    makeVirtualFilesReadOnly(python.FS);
    const runner = python.toPy({ source: data.source, input: data.stdin, arguments: data.arguments });
    let exitCode;
    try {
      exitCode = python.runPython(`
import io, sys, traceback

def _run(source, input_text, arguments):
    sys.argv[:] = ['workspace.py', *arguments]
    sys.stdin = io.StringIO(input_text)
    print_error = traceback.print_exc
    write_error = sys.stderr.write
    flush_out, flush_err = sys.stdout.flush, sys.stderr.flush
    try:
        exec(compile(source, 'workspace.py', 'exec'), {'__name__': '__main__', '__file__': 'workspace.py'})
        return 0
    except SystemExit as error:
        if error.code is None:
            return 0
        if isinstance(error.code, int):
            return error.code & 255
        write_error(str(error.code) + '\\n')
        return 1
    except BaseException:
        print_error()
        return 1
    finally:
        flush_out()
        flush_err()

_run(source, input, arguments)
`, { globals: runner });
    } finally {
      runner.destroy();
    }
    send({ status: 'exited', exitCode, stdout: stdout.result(), stderr: stderr.result() });
  } catch {
    send({ status: 'failed', stdout: stdout.result(), stderr: stderr.result() });
  }
}, { once: true });
