import { createHash, randomBytes } from 'node:crypto';
import { lstat, readFile } from 'node:fs/promises';
import { Worker } from 'node:worker_threads';

const bundle = new URL('../MCPStdio/', import.meta.url);
const launcher = new URL('./bundled-mcp-worker.mjs', import.meta.url);
const commands = new Map();
const idPattern = /^[a-z0-9][a-z0-9-]{0,31}$/;
const maximumLine = 64 * 1024;
const maxWorkers = 4;
let workerCount = 0;

async function readSmall(url, limit) {
  const info = await lstat(url);
  if (!info.isFile() || info.size > limit) throw new Error('Invalid app-bundled MCP resource');
  const source = await readFile(url, 'utf8');
  if (Buffer.byteLength(source) > limit) throw new Error('Invalid app-bundled MCP resource');
  return source;
}

export async function readBundledMcpPrograms() {
  let source;
  try { source = await readSmall(new URL('manifest.json', bundle), 16 * 1024); }
  catch (error) {
    if (error.code === 'ENOENT') return new Map();
    throw error;
  }
  const manifest = JSON.parse(source);
  if (manifest?.format !== 1 || !Array.isArray(manifest.programs) || manifest.programs.length > 8) {
    throw new Error('Invalid app-bundled MCP manifest');
  }
  const programs = new Map();
  for (const entry of manifest.programs) {
    if (!entry || !idPattern.test(entry.id) || programs.has(entry.id) || typeof entry.id !== 'string' ||
        typeof entry.title !== 'string' || !/^[a-f0-9]{64}$/.test(entry.sha256)) {
      throw new Error('Invalid app-bundled MCP program');
    }
    const source = await readSmall(new URL(`programs/${entry.id}.mjs`, bundle), 32 * 1024);
    if (createHash('sha256').update(source).digest('hex') !== entry.sha256) {
      throw new Error('App-bundled MCP program failed its digest check');
    }
    programs.set(entry.id, { id: entry.id, title: entry.title, source });
  }
  return programs;
}

export function authorizeBundledMcpPrograms(programs, ids = []) {
  if (!Array.isArray(ids) || ids.length > programs.size || new Set(ids).size !== ids.length ||
      ids.some(id => typeof id !== 'string' || !programs.has(id))) throw new Error('Choose reviewed app-bundled MCP programs');
  return new Map(ids.map(id => [id, programs.get(id)]));
}

/** Connect an upstream ACP stdio descriptor to a capability minted for this one ACP bridge. */
export class BundledMcpLease {
  #entries = new Map();
  #workers = new Set();
  #closed = false;

  connect({ name, program }) {
    if (this.#closed) throw new Error('The app-bundled MCP scope is closed');
    if (!this.#entries.has(program.id)) {
      const command = `/__dsh_ios_mcp_lease__/${randomBytes(32).toString('hex')}`;
      this.#entries.set(program.id, command);
      commands.set(command, { program, lease: this });
    }
    return { name, command: this.#entries.get(program.id), args: [], env: [] };
  }

  track(transport) {
    if (this.#closed) throw new Error('The app-bundled MCP scope is closed');
    if (workerCount >= maxWorkers) throw new Error('The app-bundled MCP Worker limit has been reached');
    this.#workers.add(transport);
    workerCount++;
    return () => { if (this.#workers.delete(transport)) workerCount--; };
  }

  async close() {
    this.#closed = true;
    for (const command of this.#entries.values()) commands.delete(command);
    this.#entries.clear();
    await Promise.allSettled([...this.#workers].map(worker => worker.close()));
  }
}

/** Called by the patched, otherwise stock DSH MCP-client stdio branch. */
export function createBundledMcpTransport(config) {
  const entry = commands.get(config.command);
  if (!entry || config.args?.length || Object.keys(config.env ?? {}).length) {
    throw new Error('Only explicitly authorized app-bundled MCP commands run on iOS');
  }
  return new WorkerMcpTransport(entry.program, entry.lease);
}

class WorkerMcpTransport {
  #program;
  #lease;
  #worker;
  #buffer = Buffer.alloc(0);
  #close;
  #release;

  constructor(program, lease) {
    this.#program = program;
    this.#lease = lease;
  }

  async start() {
    if (this.#worker || this.#close) throw new Error('The app-bundled MCP transport has already been started');
    this.#release = this.#lease.track(this);
    try {
      const worker = this.#worker = new Worker(launcher, {
        workerData: this.#program, env: {}, execArgv: [], argv: [], stdin: true, stdout: true, stderr: true,
        // NodeMobile's raw descriptor sweep can close a guarded iOS descriptor during Worker teardown.
        // Bundled programs use virtual stdio, and the launcher blocks filesystem APIs before running them.
        trackUnmanagedFds: process.platform !== 'ios',
        resourceLimits: { maxOldGenerationSizeMb: 64, stackSizeMb: 4 },
      });
      worker.stderr.resume();
      worker.stdin.on('error', () => {});
      worker.stdout.on('data', chunk => this.#receive(chunk));
      worker.on('error', () => this.#fail('The app-bundled MCP program could not run'));
      worker.once('exit', () => {
        this.#release?.();
        this.#worker = undefined;
        this.onclose?.();
      });
    } catch (error) {
      this.#release();
      throw error;
    }
  }

  #receive(chunk) {
    if (this.#close) return;
    const buffer = Buffer.concat([this.#buffer, chunk]);
    const decoder = new TextDecoder('utf-8', { fatal: true });
    let start = 0;
    try {
      for (let end = buffer.indexOf(10); end !== -1; end = buffer.indexOf(10, start)) {
        if (end - start > maximumLine) throw new Error();
        const message = JSON.parse(decoder.decode(buffer.subarray(start, end)));
        if (!message || Array.isArray(message) || message.jsonrpc !== '2.0') throw new Error();
        this.onmessage?.(message);
        start = end + 1;
      }
      this.#buffer = buffer.subarray(start);
      if (this.#buffer.length > maximumLine) throw new Error();
    } catch { this.#fail('The app-bundled MCP program sent an invalid stdio frame'); }
  }

  #fail(message) {
    if (this.#close) return;
    this.onerror?.(new Error(message));
    void this.close();
  }

  async send(message) {
    const worker = this.#worker;
    if (!worker || this.#close) throw new Error('The app-bundled MCP transport is closed');
    const line = JSON.stringify(message) + '\n';
    if (Buffer.byteLength(line) > maximumLine) throw new Error('The app-bundled MCP request exceeds its line limit');
    await new Promise((resolve, reject) => worker.stdin.write(line, error => error ? reject(error) : resolve()));
  }

  close() {
    this.#close ??= (async () => {
      this.#buffer = Buffer.alloc(0);
      this.#worker?.stdin.destroy();
      await this.#worker?.terminate();
    })();
    return this.#close;
  }
}
