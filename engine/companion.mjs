import { spawn } from 'node:child_process';
import { randomBytes, timingSafeEqual } from 'node:crypto';
import { once } from 'node:events';
import { constants } from 'node:fs';
import { access, mkdir, open, readFile, realpath, stat, writeFile } from 'node:fs/promises';
import { createServer } from 'node:https';
import { dirname, isAbsolute, resolve } from 'node:path';
import { PassThrough, Transform } from 'node:stream';
import { StringDecoder } from 'node:string_decoder';
import { setTimeout as delay } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';
import { AcpHttpChannel } from './acp-http.mjs';
import { createRuntime } from './runtime.mjs';
import { MobileTransport } from './transport.mjs';
import { canonicalDirectory, contains } from './workspace.mjs';

const prefix = '/v1/companion';
const runners = new Set(['dsh', 'codex', 'claude-code']);
const companionModes = {
  codex: new Set(['read-only']),
  'claude-code': new Set(['default', 'plan']),
};
const ticketLifetime = 5 * 60_000;
const maximumGrantLifetime = 24 * 60 * 60_000;
const maximumAdapterFrame = 2 * 1024 * 1024;
const maximumPendingAdapterRequests = 512;
const allowedIDs = value => typeof value === 'string' || Number.isSafeInteger(value);
const secret = () => randomBytes(32).toString('base64url');
const isObject = value => value !== null && typeof value === 'object' && !Array.isArray(value);

function authorized(request, token) {
  if (!token || typeof request.headers.authorization !== 'string') return false;
  const received = Buffer.from(request.headers.authorization);
  const expected = Buffer.from('Bearer ' + token);
  return received.length === expected.length && timingSafeEqual(received, expected);
}

function respond(response, status, body) {
  response.writeHead(status, {
    'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff',
    ...(body ? { 'Content-Type': 'application/json' } : {}),
  });
  response.end(body ? JSON.stringify(body) : undefined);
}

function prepareFrame(frame, workspace) {
  const { id, method, params: p } = frame;
  if (method === undefined) {
    if (allowedIDs(id) && (isObject(frame.result) || isObject(frame.error))) return frame;
    throw new Error('Invalid ACP client response');
  }
  if (!isObject(p)) throw new Error('ACP request parameters must be an object');
  function sessionID() {
    if (typeof p.sessionId !== 'string' || !p.sessionId || p.sessionId.length > 256) {
      throw new Error('Invalid ACP session ID');
    }
    return p.sessionId;
  }
  if (method === 'session/cancel') {
    if (id !== undefined) throw new Error('Invalid cancellation');
    return { jsonrpc: '2.0', method, params: { sessionId: sessionID() } };
  }
  if (!allowedIDs(id)) throw new Error('An ACP request ID is required');
  function atWorkspace() {
    if (p.cwd != null && p.cwd !== workspace) throw new Error('This companion serves one configured workspace');
    if (p.mcpServers !== undefined && (!Array.isArray(p.mcpServers) || p.mcpServers.length > 0)) {
      throw new Error('This companion uses operator-managed connectors');
    }
    if (p.additionalDirectories !== undefined) throw new Error('Additional workspaces are unavailable');
  }
  let params;
  switch (method) {
    case 'initialize':
      if (p.protocolVersion !== 1) throw new Error('This companion supports ACP protocol version 1');
      params = { protocolVersion: 1, clientCapabilities: {} };
      break;
    case 'session/new':
    case 'session/load':
    case 'session/resume':
      atWorkspace();
      params = { cwd: workspace, mcpServers: [] };
      if (method !== 'session/new') params.sessionId = sessionID();
      break;
    case 'session/list':
      atWorkspace();
      params = { cwd: workspace };
      if (typeof p.cursor === 'string') params.cursor = p.cursor;
      break;
    case 'session/prompt':
      if (!Array.isArray(p.prompt) || !p.prompt.length || p.prompt.length > 32 ||
          p.prompt.some(block => block?.type !== 'text' || typeof block.text !== 'string')) {
        throw new Error('This companion accepts text prompt blocks');
      }
      params = { sessionId: sessionID(), prompt: p.prompt.map(({ type, text }) => ({ type, text })) };
      break;
    case 'session/close':
      params = { sessionId: sessionID() };
      break;
    case 'session/set_mode':
      if (typeof p.modeId !== 'string' || !p.modeId || p.modeId.length > 64) throw new Error('Invalid ACP mode');
      params = { sessionId: sessionID(), modeId: p.modeId };
      break;
    default: throw new Error('This ACP method is unavailable through the companion');
  }
  return { jsonrpc: '2.0', id, method, params };
}

async function openStdio(command, workspace, received) {
  // This executable and its environment are selected by the local operator.
  // The phone sends ACP frames, never launch arguments or environment variables.
  const child = spawn(command.executable, command.args ?? [], {
    cwd: workspace, stdio: ['pipe', 'pipe', 'ignore'], shell: false, windowsHide: true,
  });
  const output = new PassThrough();
  const decoder = new StringDecoder('utf8');
  let tail = '';
  const frames = new Transform({
    transform(chunk, encoding, callback) {
      try {
        const lines = (tail + decoder.write(chunk)).split('\n');
        tail = lines.pop();
        if (Buffer.byteLength(tail) > maximumAdapterFrame) throw new Error('ACP frame is too large');
        for (const line of lines) {
          if (!line.trim()) continue;
          if (Buffer.byteLength(line) > maximumAdapterFrame) throw new Error('ACP frame is too large');
          const frame = JSON.parse(line);
          if (frame?.jsonrpc !== '2.0') throw new Error('Invalid ACP frame from adapter');
          received(frame);
          this.push(line + '\n');
        }
        callback();
      } catch {
        callback(new Error('Invalid ACP adapter output'));
      }
    },
  });
  frames.once('error', () => output.destroy());
  child.stdout.pipe(frames).pipe(output);
  child.stdin.on('error', () => output.destroy());
  child.stdout.on('error', () => output.destroy());
  const closed = new Promise(resolveClosed => child.once('close', resolveClosed));
  try {
    await once(child, 'spawn');
  } catch {
    output.destroy();
    throw new Error('The configured ACP adapter could not be started');
  }
  let closing;
  return {
    input: child.stdin, output,
    close() {
      return closing ??= (async () => {
        child.stdin.destroy();
        frames.destroy();
        output.destroy();
        if (child.exitCode !== null || child.signalCode !== null) return;
        child.kill();
        if (await Promise.race([closed.then(() => true), delay(3000, false, { ref: false })])) return;
        child.kill('SIGKILL');
        await closed;
      })();
    },
  };
}

async function createRunner(configuration, workspace) {
  if (configuration.runner === 'dsh') {
    if (!isAbsolute(configuration.stateDirectory ?? '') || !isObject(configuration.model)) {
      throw new Error('DSH companion requires its own state directory and model configuration');
    }
    await mkdir(configuration.stateDirectory, { recursive: true, mode: 0o700 });
    const state = await canonicalDirectory(configuration.stateDirectory);
    if (contains(workspace, state) || contains(state, workspace) ||
        (process.platform !== 'win32' && ((await stat(state)).mode & 0o077) !== 0)) {
      throw new Error('Use a private companion state directory separate from the workspace');
    }
    const { provider, model, apiKey, baseURL } = configuration.model;
    const transport = new MobileTransport();
    const runtime = await createRuntime(state, transport);
    try {
      await runtime.dispatch('initialize', { cwd: workspace, provider, model, apiKey, baseURL, approvalRequests: true });
    } catch {
      await runtime.close().catch(() => {});
      throw new Error('The companion could not initialize its DSH model');
    }
    return { openAcp: () => runtime.openAcp(), close: () => runtime.close() };
  }
  const command = configuration.adapter;
  if (!isObject(command) || typeof command.executable !== 'string' || !isAbsolute(command.executable) ||
      (command.args !== undefined && (!Array.isArray(command.args) ||
        command.args.some(value => typeof value !== 'string')))) {
    throw new Error('This runner requires a locally configured absolute ACP adapter executable');
  }
  const executable = await realpath(command.executable);
  if (!(await stat(executable)).isFile()) throw new Error('The ACP adapter is unavailable');
  await access(executable, constants.X_OK);
  const allowedModes = command.allowedModes ?? [];
  if (!Array.isArray(allowedModes) || new Set(allowedModes).size !== allowedModes.length ||
      allowedModes.some(mode => !companionModes[configuration.runner].has(mode))) {
    throw new Error('This runner does not support one or more configured companion modes');
  }
  const allowedSessions = new Set();
  let pending = new Map();
  let sessionsOnWire = new Map();
  return {
    openAcp() {
      const requests = new Map();
      const activeModes = new Map();
      pending = requests;
      sessionsOnWire = activeModes;
      return openStdio({ ...command, executable }, workspace, frame => {
        if (frame.method === 'session/update') {
          const { sessionId, update } = frame.params ?? {};
          const state = activeModes.get(sessionId);
          if (state && update?.sessionUpdate === 'current_mode_update') {
            state.current = allowedModes.includes(update.currentModeId) ? update.currentModeId : undefined;
          }
        }
        if (frame.method !== undefined) return;
        const request = requests.get(frame.id);
        requests.delete(frame.id);
        if (!request || !isObject(frame.result)) return;
        const { method, sessionId, modeId } = request;
        if (method === 'session/new' || method === 'session/load' || method === 'session/resume') {
          const id = method === 'session/new' ? frame.result.sessionId : sessionId;
          if (typeof id !== 'string' || !id || id.length > 256) return;
          allowedSessions.add(id);
          const { availableModes, currentModeId } = frame.result.modes ?? {};
          if (allowedModes.length > 0) {
            const announced = Array.isArray(availableModes)
              ? allowedModes.filter(mode => availableModes.some(option => option?.id === mode)) : [];
            activeModes.set(id, {
              announced: new Set(announced),
              current: allowedModes.includes(currentModeId) ? currentModeId : undefined,
            });
          }
        } else if (method === 'session/set_mode') {
          const state = activeModes.get(sessionId);
          if (state) state.current = modeId;
        } else if (method === 'session/close') {
          activeModes.delete(sessionId);
        }
      });
    },
    prepareFrame(frame) {
      if (frame.method === 'session/list') throw new Error('Use sessions created through this companion');
      const session = frame.params?.sessionId;
      if (session !== undefined && !allowedSessions.has(session)) {
        throw new Error('Unknown session for this companion');
      }
      const modes = sessionsOnWire.get(session);
      if (frame.method === 'session/set_mode') {
        const mode = frame.params.modeId;
        if (!allowedModes.includes(mode) || !modes?.announced.has(mode)) {
          throw new Error('This ACP mode is not allowed by the companion session');
        }
      }
      if (frame.method === 'session/prompt' && allowedModes.length > 0 &&
          (!modes || !allowedModes.includes(modes.current) || !modes.announced.has(modes.current))) {
        throw new Error('Select an allowed ACP mode before prompting');
      }
      if (frame.method !== undefined && frame.id !== undefined) {
        if (pending.has(frame.id)) throw new Error('A request with this ACP ID is already pending');
        if (pending.size >= maximumPendingAdapterRequests) throw new Error('The ACP adapter has too many pending requests');
        pending.set(frame.id, { method: frame.method, sessionId: session, modeId: frame.params?.modeId });
      }
      return frame;
    },
    close: async () => {},
  };
}

/** Start one explicitly selected runner and one workspace behind a direct HTTPS origin. */
export async function startCompanion(configuration) {
  const {
    listenAddress = '127.0.0.1', port = 8787, publicHost, tls,
    runner, grantLifetime = maximumGrantLifetime,
  } = configuration;
  if (!runners.has(runner) || typeof publicHost !== 'string' || !/^[a-z0-9.-]+$/i.test(publicHost) ||
      !Number.isSafeInteger(port) || port < 0 || port > 65535 ||
      !Number.isSafeInteger(grantLifetime) || grantLifetime < 1000 || grantLifetime > maximumGrantLifetime ||
      !tls?.key || !tls?.cert) throw new Error('Invalid companion listener configuration');
  const workspace = await canonicalDirectory(configuration.workspace);
  const engine = await createRunner(configuration, workspace);
  const channel = new AcpHttpChannel({
    openAcp: engine.openAcp,
    prepareAcpFrame(frame) {
      const prepared = prepareFrame(frame, workspace);
      if (prepared.method === 'session/set_mode' && !engine.prepareFrame) {
        throw new Error('This ACP method is unavailable through the companion');
      }
      return engine.prepareFrame ? engine.prepareFrame(prepared) : prepared;
    },
  });
  let offer;
  let grant;
  let closing;
  let retiringGrant;
  let endpoint;

  function revoke() {
    if (grant) clearTimeout(grant.timer);
    grant = undefined;
    // Re-pairing is unavailable unless the previous connection closed successfully.
    return retiringGrant ??= channel.close().then(() => { retiringGrant = undefined; });
  }

  async function handle(request, response) {
    if (closing || !endpoint || request.headers.host?.toLowerCase() !== endpoint.host.toLowerCase() ||
        request.headers.origin !== undefined || request.headers['sec-fetch-site'] !== undefined) {
      respond(response, 403);
      return;
    }
    if (request.method === 'POST' && request.url === prefix + '/pair') {
      if (grant || retiringGrant || !offer || offer.expiresAt <= Date.now() || !authorized(request, offer.code)) {
        respond(response, 401);
        return;
      }
      offer = undefined;
      const token = secret();
      const expiresAt = Date.now() + grantLifetime;
      const timer = setTimeout(() => revoke().catch(() => {}), grantLifetime).unref();
      grant = { token, expiresAt, timer };
      respond(response, 201, { token, runner, workspace, expiresAt, protocolVersion: 1 });
      return;
    }
    if (!grant || grant.expiresAt <= Date.now() || !authorized(request, grant.token)) {
      respond(response, 401);
      return;
    }
    if (request.method === 'DELETE' && request.url === prefix + '/pair') {
      await revoke();
      respond(response, 204);
    } else if (request.method === 'GET' && request.url === prefix + '/acp/output') {
      await channel.open(response);
      if (response.statusCode === 200 && !response.writableEnded && !response.destroyed) response.write('\n');
    } else if (request.method === 'POST' && request.url === prefix + '/acp/input') {
      await channel.submit(request, response);
    } else {
      respond(response, 404);
    }
  }

  let server;
  try {
    server = createServer({ key: tls.key, cert: tls.cert, minVersion: 'TLSv1.2',
      requestTimeout: 30_000, headersTimeout: 10_000, maxHeaderSize: 8192,
    }, (request, response) => {
      handle(request, response).catch(() => response.destroy());
    });
    server.maxConnections = 24;
    server.maxRequestsPerSocket = 256;
    server.listen(port, listenAddress);
    await once(server, 'listening');
    endpoint = new URL('https://' + publicHost + ':' + server.address().port);
  } catch {
    server?.close();
    await engine.close();
    throw new Error('The companion could not open its HTTPS listener');
  }

  return {
    endpoint: endpoint.origin,
    workspace,
    issuePairing() {
      if (closing || grant || retiringGrant) throw new Error('Revoke the active pairing before issuing another');
      offer = { code: secret(), expiresAt: Date.now() + ticketLifetime };
      return { endpoint: endpoint.origin, runner, ...offer };
    },
    close() {
      return closing ??= (async () => {
        offer = undefined;
        const connections = new Promise((done, fail) => server.close(error => error ? fail(error) : done()));
        server.closeAllConnections();
        try {
          await revoke();
        } finally {
          try { await engine.close(); } finally { await connections; }
        }
      })();
    },
  };
}

async function main() {
  if (process.version !== 'v24.23.0' || process.argv.length !== 4) {
    throw new Error('Use Node.js 24.23.0: node engine/companion.mjs CONFIG.json PAIRING.json');
  }
  const [workspaceConfig, destination] = process.argv.slice(2);
  const configPath = await realpath(workspaceConfig);
  const file = await open(configPath, 'r');
  let configuration;
  try {
    const state = await file.stat();
    if (!state.isFile() || (state.mode & 0o077) !== 0 || state.size > 64 * 1024) {
      throw new Error('Protect the local companion configuration with file mode 0600');
    }
    configuration = JSON.parse(await file.readFile('utf8'));
  } finally {
    await file.close();
  }
  const workspace = await canonicalDirectory(configuration.workspace);
  const parent = await canonicalDirectory(resolve(dirname(destination)));
  const { keyFile, certFile } = configuration.tls;
  const keyPath = await realpath(keyFile);
  if ([parent, configPath, keyPath].some(path => contains(workspace, path))) {
    throw new Error('Keep private companion files outside the configured workspace');
  }
  const [key, cert] = await Promise.all([readFile(keyPath), readFile(certFile)]);
  const companion = await startCompanion({ ...configuration, workspace, tls: { key, cert } });
  const stop = () => companion.close().catch(() => { process.exitCode = 1; });
  process.once('SIGINT', stop);
  process.once('SIGTERM', stop);
  try {
    await writeFile(destination, JSON.stringify(companion.issuePairing()) + '\n', { mode: 0o600, flag: 'wx' });
  } catch {
    await companion.close();
    throw new Error('Use a new private path for the pairing file');
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  main().catch(() => {
    console.error('Companion startup failed. Check the local configuration, TLS files, and unused pairing path.');
    process.exitCode = 1;
  });
}
