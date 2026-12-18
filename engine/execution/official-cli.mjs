import { lstat, mkdtemp, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Worker } from 'node:worker_threads';

const bundleDirectory = fileURLToPath(new URL('../OfficialCLI/', import.meta.url));
const entry = new URL('./official-cli-worker.mjs', import.meta.url);
const modes = ['version', 'help', 'headlessDefaults'];
const limit = 48 * 1024;

async function capture(cli, scratch, mode, shutdown) {
  const controller = AbortSignal.any([shutdown, AbortSignal.timeout(10_000)]);
  const worker = new Worker(entry, {
    workerData: { cli, scratch, mode, limit }, argv: [], execArgv: [], env: {}, stdout: true, stderr: true,
    resourceLimits: { maxOldGenerationSizeMb: 72, stackSizeMb: 4 },
  });
  const stop = () => { void worker.terminate().catch(() => {}); };
  let result;
  let failure;
  worker.stdout.resume();
  worker.stderr.resume();
  worker.once('message', message => { result = message; });
  worker.once('error', error => { failure = error; });
  const finished = new Promise(resolve => worker.once('exit', resolve));
  controller.addEventListener('abort', stop, { once: true });
  if (controller.aborted) stop();
  try {
    const code = await finished;
    controller.throwIfAborted();
    if (failure) throw failure;
    if (!result) throw new Error(`The DSH ${mode} diagnostic exited before returning its output (${code})`);
    const { overflow, stdout, stderr } = result;
    if (overflow) throw new Error('The DSH diagnostic output exceeded its size limit');
    if (code !== 0 || !stdout.trim() || stderr.trim()) {
      throw new Error(`The DSH ${mode} diagnostic failed (${code}, ${Buffer.byteLength(stdout)} output bytes). ${stderr.trim().slice(0, 1024)}`);
    }
    return { output: stdout };
  } finally {
    controller.removeEventListener('abort', stop);
  }
}

export function openOfficialCLI(dataDirectory, bundle = bundleDirectory) {
  const cli = join(bundle, 'launcher', 'lib', 'bin.js');
  const shutdown = new AbortController();
  let active;

  async function info() {
    try { return { available: (await lstat(cli)).isFile() }; }
    catch (error) {
      if (error.code === 'ENOENT') return { available: false };
      throw error;
    }
  }

  async function run(mode) {
    if (!(await info()).available) throw new Error('The official DSH diagnostic CLI is not shipped');
    shutdown.signal.throwIfAborted();
    const scratch = await mkdtemp(join(dataDirectory, '.official-cli-'));
    try { return await capture(cli, scratch, mode, shutdown.signal); }
    finally { await rm(scratch, { force: true, recursive: true }); }
  }

  return {
    async dispatch(action, params) {
      shutdown.signal.throwIfAborted();
      if (action === 'info' && Object.keys(params).length === 0) return info();
      if (action !== 'run' || Object.keys(params).length !== 1 || !modes.includes(params.mode)) {
        throw new Error('Choose a fixed DSH diagnostic');
      }
      if (active) throw new Error('A DSH diagnostic is already running');
      active = run(params.mode);
      try { return await active; }
      finally { active = undefined; }
    },
    async close() {
      shutdown.abort();
      await active?.catch(() => {});
    },
  };
}
