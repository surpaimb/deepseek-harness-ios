import { StringDecoder } from 'node:string_decoder';
import { Worker } from 'node:worker_threads';
import { bundledNodePrograms } from './node-programs/index.mjs';

const maximumInputBytes = 64 * 1024;
const maximumOutputBytes = 64 * 1024;
const maximumConcurrentRuns = 4;
const maximumRunMilliseconds = 5_000;
const workerEntry = new URL('./node-program-worker.mjs', import.meta.url);
let activeRuns = 0;

export const bundledNodeProgramNames = Object.freeze(Object.keys(bundledNodePrograms).sort());

function capture(stream) {
  const chunks = [];
  let size = 0;
  let truncated = false;
  stream.on('data', chunk => {
    const retained = chunk.subarray(0, maximumOutputBytes - size);
    if (retained.length > 0) chunks.push(retained);
    size += retained.length;
    if (retained.length < chunk.length) truncated = true;
  });
  return { read() {
    const bytes = Buffer.concat(chunks, size);
    const decoder = new StringDecoder('utf8');
    const text = truncated ? decoder.write(bytes) : decoder.end(bytes);
    return { text, truncated };
  } };
}

function output(stdout = '', stderr = '', exitCode = 0) {
  return { stdout, stderr, exitCode };
}

export async function runBundledNode([name, ...args], { stdin = '', files = {}, signal } = {}) {
  signal?.throwIfAborted();
  if (args.length === 0 && name === '--version') return output(process.version + '\n');
  if (args.length === 0 && name === '--list') return output(bundledNodeProgramNames.join('\n') + '\n');
  if (!Object.hasOwn(bundledNodePrograms, name)) {
    return output('', 'Use node --version, node --list, or select a bundled program.\n', 2);
  }
  if (args.length > 64 || args.some(argument => typeof argument !== 'string' || Buffer.byteLength(argument) > 4096) ||
      typeof stdin !== 'string' || Object.values(files).some(text => typeof text !== 'string') ||
      Buffer.byteLength(stdin) + Object.values(files).reduce((size, text) => size + Buffer.byteLength(text), 0) > maximumInputBytes) {
    return output('', 'Node program arguments or inputs exceed the size limit.\n', 2);
  }
  if (activeRuns >= maximumConcurrentRuns) return output('', 'The bundled Node runner is at capacity.\n', 1);
  activeRuns += 1;
  try {
    const worker = new Worker(workerEntry, {
      workerData: { name, input: { args, stdin, files } },
      argv: [], execArgv: [], env: {}, stdout: true, stderr: true,
      resourceLimits: { maxOldGenerationSizeMb: 48, maxYoungGenerationSizeMb: 12, stackSizeMb: 2 },
    });
    const stdout = capture(worker.stdout);
    const stderr = capture(worker.stderr);
    let failed = false;
    const terminate = () => { void worker.terminate().catch(() => {}); };
    const completed = new Promise(resolve => {
      worker.once('error', () => { failed = true; });
      worker.once('exit', resolve);
    });
    const deadline = AbortSignal.timeout(maximumRunMilliseconds);
    const runSignal = signal ? AbortSignal.any([signal, deadline]) : deadline;
    runSignal.addEventListener('abort', terminate, { once: true });
    if (runSignal.aborted) terminate();
    try {
      const exitCode = await completed;
      signal?.throwIfAborted();
      if (deadline.aborted) return output('', 'The bundled Node program timed out.\n', 124);
      const out = stdout.read();
      const err = stderr.read();
      return {
        stdout: out.text, stderr: failed ? 'The bundled Node worker stopped unexpectedly.\n' : err.text,
        exitCode: failed ? 1 : exitCode, ...(out.truncated || err.truncated ? { truncated: true } : {}),
      };
    } finally {
      runSignal.removeEventListener('abort', terminate);
    }
  } finally {
    activeRuns -= 1;
  }
}
