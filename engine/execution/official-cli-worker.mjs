import { pathToFileURL } from 'node:url';
import { parentPort, workerData } from 'node:worker_threads';
import { blockNetworkAndProcesses } from './offline-worker-guard.mjs';

const { cli, scratch, mode, limit } = workerData;
const args = new Map([
  ['version', ['--version']],
  ['help', ['--help']],
  ['headlessDefaults', ['--profile', 'headless', '--dump-default-config']],
]).get(mode);
if (!args) throw new Error('Choose a fixed DSH diagnostic');
blockNetworkAndProcesses();
process.env.DSH_HOME = scratch;
process.env.HOME = scratch;
process.cwd = () => scratch;
process.argv = [process.execPath, cli, ...args];

// Commander exits right after printing help or version. Capture the writes in
// the Worker before emulating that exit so stdout cannot be lost on iOS.
const stdout = [];
const stderr = [];
let size = 0;
const capture = chunks => (value, encoding, callback) => {
  const chunk = typeof value === 'string' ? Buffer.from(value, typeof encoding === 'string' ? encoding : 'utf8') : Buffer.from(value);
  size += chunk.length;
  if (size <= limit) chunks.push(chunk);
  const complete = typeof encoding === 'function' ? encoding : callback;
  if (typeof complete === 'function') queueMicrotask(complete);
  return true;
};
process.stdout.write = capture(stdout);
process.stderr.write = capture(stderr);
const exit = Symbol('exit official DSH diagnostic');
process.exit = code => { process.exitCode = code ?? process.exitCode ?? 0; throw exit; };
const { runCli } = await import(pathToFileURL(cli));
try { await runCli(); }
catch (error) { if (error !== exit) throw error; }
parentPort.postMessage({
  overflow: size > limit,
  stdout: Buffer.concat(stdout).toString('utf8'),
  stderr: Buffer.concat(stderr).toString('utf8'),
});
