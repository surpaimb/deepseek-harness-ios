import { createHash } from 'node:crypto';
import { cp, lstat, mkdir, readFile, realpath, rename, rm, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Worker } from 'node:worker_threads';
import { contains } from '../workspace.mjs';

const managerVersion = '11.28.5';
const pkg = Object.freeze({
  id: 'spdx-licenses',
  name: 'spdx-license-ids',
  version: '3.0.22',
  license: 'CC0-1.0',
});
const assets = new Map([
  ['index.json', '64ece3b6c73f6dcd0bfbf5e34cd3608e2ae6b01e7885419cdb3a36a60572d075'],
  ['deprecated.json', '29c9e630daa0adc09dec96ddeb6f81d1046210e81824bebda6486250450fb130'],
]);
const defaultBundle = fileURLToPath(new URL('../OfflinePackages/', import.meta.url));
const entry = new URL('./offline-pnpm-worker.mjs', import.meta.url);

async function exists(path) {
  try { return await lstat(path); }
  catch (error) {
    if (error.code === 'ENOENT') return undefined;
    throw error;
  }
}

async function dataAsset(directory, name) {
  if (!assets.has(name)) throw new Error('Unknown offline package asset');
  const path = join(directory, name);
  const info = await lstat(path);
  if (!info.isFile() || info.nlink !== 1 || info.size > 64 * 1024) throw new Error('Invalid offline package asset');
  const data = await readFile(path);
  if (createHash('sha256').update(data).digest('hex') !== assets.get(name)) {
    throw new Error('Offline package asset digest mismatch');
  }
  const items = JSON.parse(data.toString('utf8'));
  if (!Array.isArray(items) || !items.every(item => typeof item === 'string')) throw new Error('Invalid SPDX identifier array');
  return { data, items };
}

async function runPnpm(workspace, cli, signal) {
  const worker = new Worker(entry, {
    workerData: { cli, project: workspace, store: join(workspace, 'store') },
    argv: [], execArgv: [], env: {}, stdout: true, stderr: true,
    resourceLimits: { maxOldGenerationSizeMb: 112, maxYoungGenerationSizeMb: 16, stackSizeMb: 4 },
  });
  const controller = AbortSignal.any([signal, AbortSignal.timeout(20_000)]);
  const terminate = () => { void worker.terminate().catch(() => {}); };
  let diagnostics = '';
  for (const stream of [worker.stdout, worker.stderr]) {
    stream.on('data', chunk => {
      if (diagnostics.length < 16_384) diagnostics += chunk.toString('utf8').slice(0, 16_384 - diagnostics.length);
    });
  }
  let failure;
  worker.once('error', error => { failure = error; });
  const exit = new Promise(resolve => worker.once('exit', resolve));
  controller.addEventListener('abort', terminate, { once: true });
  if (controller.aborted) terminate();
  try {
    const status = await exit;
    controller.throwIfAborted();
    if (failure) throw failure;
    if (status !== 0 || !diagnostics.includes(`using pnpm v${managerVersion}`)) {
      throw new Error(`The packaged pnpm install failed (${status}). ${diagnostics.trim()}`);
    }
  } finally {
    controller.removeEventListener('abort', terminate);
  }
}

export function openOfflinePackages(dataDirectory, bundle = defaultBundle) {
  const root = join(dataDirectory, 'offline-packages');
  const destination = join(root, pkg.id);
  const scratch = join(root, '.installing');
  const profile = join(bundle, 'profiles', pkg.id);
  const cli = join(bundle, 'cli', 'bin', 'pnpm.mjs');
  const shutdown = new AbortController();
  let tail = Promise.resolve();

  async function catalog() {
    const available = Boolean((await exists(cli))?.isFile() && (await exists(join(profile, 'store', 'v11', 'index.db')))?.isFile());
    const installed = (await exists(destination))?.isDirectory() ?? false;
    return { available, ...(available ? { managerVersion } : {}),
      packages: available || installed ? [{ ...pkg, installed, assets: [...assets.keys()] }] : [] };
  }

  async function install() {
    const before = await catalog();
    if (!before.available) throw new Error('The offline pnpm profile is not shipped with this app');
    if (before.packages[0].installed) {
      for (const asset of assets.keys()) await dataAsset(destination, asset);
      return before;
    }
    await mkdir(root, { recursive: true, mode: 0o700 });
    // A terminated app can leave its previous scratch contents behind.
    await rm(scratch, { recursive: true, force: true });
    await mkdir(scratch, { mode: 0o700 });
    try {
      const project = join(scratch, 'project');
      await cp(profile, project, { recursive: true, errorOnExist: true, force: false });
      await runPnpm(project, cli, shutdown.signal);
      const resolved = await realpath(join(project, 'node_modules', pkg.name));
      if (!contains(await realpath(project), resolved)) throw new Error('pnpm resolved a package outside the temporary project');
      const next = join(scratch, 'approved-data');
      await mkdir(next, { mode: 0o700 });
      for (const asset of assets.keys()) {
        const { data } = await dataAsset(resolved, asset);
        await writeFile(join(next, asset), data, { mode: 0o600, flag: 'wx' });
      }
      shutdown.signal.throwIfAborted();
      await rename(next, destination);
      return await catalog();
    } finally {
      await rm(scratch, { recursive: true, force: true });
    }
  }

  async function dispatch(action, params) {
    shutdown.signal.throwIfAborted();
    if (action === 'catalog' && Object.keys(params).length === 0) return catalog();
    if (params.id !== pkg.id || Object.keys(params).some(key => !['id', ...(action === 'read' ? ['asset'] : [])].includes(key))) {
      throw new Error('Use a packaged offline profile');
    }
    if (action === 'install') return install();
    if (action === 'remove') {
      await rm(destination, { recursive: true, force: true });
      return catalog();
    }
    if (action === 'read') {
      if (!(await exists(destination))?.isDirectory()) throw new Error('Install the offline package first');
      const { items } = await dataAsset(destination, params.asset);
      return { items };
    }
    throw new Error('Choose catalog, install, read, or remove');
  }

  return {
    dispatch(action, params = {}) {
      const operation = tail.then(() => dispatch(action, params));
      tail = operation.catch(() => {});
      return operation;
    },
    async close() {
      shutdown.abort();
      await tail;
    },
  };
}
