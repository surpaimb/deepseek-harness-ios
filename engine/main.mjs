import { once } from 'node:events';
import { mkdir, rename, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { dirname, isAbsolute } from 'node:path';
import { createHttpRuntime, matchesBearer, RuntimeScopes } from './scoped-runtime.mjs';
import { canonicalDirectory } from './workspace.mjs';

async function parseRequest(request) {
  const maxBodyBytes = 16 * 1024 * 1024;
  const parts = [];
  let size = 0;
  for await (const chunk of request) {
    size += chunk.length;
    if (size > maxBodyBytes) throw new Error('Request body is too large');
    parts.push(chunk);
  }
  const frame = JSON.parse(Buffer.concat(parts).toString('utf8'));
  if (!frame || !['string', 'number'].includes(typeof frame.id) || typeof frame.method !== 'string' ||
      (frame.params !== undefined && (!frame.params || typeof frame.params !== 'object' || Array.isArray(frame.params)))) {
    throw new Error('Expected a request with an id, method, and object params');
  }
  return frame;
}

function send(response, status, value) {
  response.writeHead(status, {
    'Content-Type': 'application/json', 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff',
  });
  response.end(JSON.stringify(value));
}

function readParentPipeToken() {
  const input = process.stdin;
  return new Promise((resolve, reject) => {
    let received = '';
    function finish(error, token) {
      input.pause();
      input.off('data', read);
      input.off('end', ended);
      input.off('error', finish);
      if (error) reject(error);
      else resolve(token);
    }
    function ended() {
      finish(new Error('The runtime owner closed the startup pipe'));
    }
    function read(chunk) {
      if (received.length + chunk.length > 257) {
        finish(new Error('The runtime owner sent an invalid startup token'));
        return;
      }
      received += chunk.toString('utf8');
      if (received.includes('\n')) finish(null, received.endsWith('\n') ? received.slice(0, -1) : '');
    }
    input.on('end', ended);
    input.on('error', finish);
    input.on('data', read);
  });
}

async function main() {
  const [readyPath, tokenArgument, dataPath, ...options] = process.argv.slice(2);
  const scoped = options[0] === 'scoped';
  const [profile, ...extra] = scoped ? options.slice(1) : options;
  if (!readyPath || !isAbsolute(readyPath) || !dataPath || !isAbsolute(dataPath) ||
      !tokenArgument || extra.length > 0 ||
      (profile !== undefined && profile !== 'digidem-24.20.0-0')) {
    throw new Error('Expected an absolute readiness path, a random bearer token, an absolute data directory, and a supported startup profile');
  }
  const parentOwned = tokenArgument === 'macos-parent-pipe';
  if (parentOwned && (process.platform !== 'darwin' || process.versions.mobile || profile !== undefined)) {
    throw new Error('The runtime owner pipe requires desktop macOS Node.js');
  }
  if (profile === 'digidem-24.20.0-0') {
    if (process.platform !== 'ios' || process.arch !== 'arm64' || process.version !== 'v24.20.0' ||
        process.versions.mobile !== '24.20.0-0') {
      throw new Error('The Digidem compatibility profile requires iOS arm64 NodeMobile 24.20.0-0');
    }
  } else if (process.version !== 'v24.23.0') {
    throw new Error('The embedded engine requires Node.js 24.23.0');
  }
  const token = parentOwned ? await readParentPipeToken() : tokenArgument;
  if (!/^[a-zA-Z0-9_-]{32,256}$/.test(token)) throw new Error('Expected a random bearer token');

  await mkdir(dataPath, { recursive: true, mode: 0o700 });
  await mkdir(dirname(readyPath), { recursive: true, mode: 0o700 });
  const dataDirectory = await canonicalDirectory(dataPath);
  const expectedAuth = Buffer.from(`Bearer ${token}`);
  const scopes = scoped ? new RuntimeScopes(dataDirectory) : undefined;
  const legacy = scopes ? undefined : await createHttpRuntime(dataDirectory);
  let closing;

  async function handle(request, response) {
    const auth = Buffer.from(request.headers.authorization ?? '');
    const control = matchesBearer(auth, expectedAuth);
    const connection = scopes ? scopes.authorize(auth) : control ? legacy : undefined;
    if (!connection && !control) {
      send(response, 401, { error: 'Unauthorized' });
      return;
    }
    if (connection && request.method === 'GET' && request.url === '/events' && !closing) {
      connection.transport.subscribe(response);
      return;
    }
    if (connection && request.method === 'GET' && request.url === '/acp/output' && !closing) {
      await connection.acp.open(response);
      return;
    }
    if (connection && request.method === 'POST' && request.url === '/acp/input' && !closing) {
      await connection.acp.submit(request, response);
      return;
    }
    if (request.method !== 'POST' || request.url !== '/rpc' || closing) {
      send(response, 404, { error: 'Endpoint unavailable' });
      return;
    }
    let id = null;
    try {
      const frame = await parseRequest(request);
      id = frame.id;
      if (closing || (connection && scopes && scopes.authorize(auth) !== connection)) {
        send(response, 401, { error: 'Runtime scope expired' });
        return;
      }
      if (control && frame.method === 'shutdown') {
        response.setHeader('Connection', 'close');
        await closeRuntime();
        send(response, 200, { id, result: {} });
        return;
      }
      const params = frame.params ?? {};
      let result;
      if (scopes && control) {
        if (frame.method === 'runtime/scope/open') result = await scopes.open(params);
        else if (frame.method === 'runtime/scope/close' && typeof params.leaseId === 'string') {
          result = await scopes.close(params.leaseId);
        } else throw new Error('Unknown runtime control method');
      } else {
        if (scopes && frame.method === 'initialize') throw new Error('The runtime scope is already initialized');
        result = await connection.dispatch(frame.method, params);
        if (scopes && scopes.authorize(auth) !== connection) {
          send(response, 401, { error: 'Runtime scope expired' });
          return;
        }
      }
      send(response, 200, { id, result });
    } catch (error) {
      if (connection && scopes && scopes.authorize(auth) !== connection) {
        send(response, 401, { error: 'Runtime scope expired' });
        return;
      }
      send(response, 200, { id, error: { code: -32603, message: error instanceof Error ? error.message : String(error) } });
    }
  }

  const server = createServer({ requestTimeout: 30_000, headersTimeout: 10_000 }, (request, response) => {
    handle(request, response).catch(() => response.destroy());
  });

  function closeRuntime() {
    return closing ??= (async () => {
      server.close();
      try {
        if (scopes) await scopes.close();
        else await legacy.close();
      } finally {
        if (parentOwned) process.stdin.destroy();
        await rm(readyPath, { force: true });
      }
    })();
  }

  const stop = () => closeRuntime().catch(() => { process.exitCode = 1; });
  if (!process.versions.mobile && (process.platform === 'win32' || process.platform === 'linux' || process.platform === 'darwin')) {
    process.once('SIGTERM', stop);
    process.once('SIGINT', stop);
  }
  try {
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    const temporary = `${readyPath}.${process.pid}.tmp`;
    await writeFile(temporary, JSON.stringify({ protocolVersion: 1, port: server.address().port }), {
      encoding: 'utf8', mode: 0o600,
    });
    await rename(temporary, readyPath);
    if (parentOwned) {
      process.stdin.once('end', stop);
      process.stdin.once('error', stop);
      process.stdin.resume();
    }
  } catch (error) {
    await closeRuntime();
    throw error;
  }
}

main().catch(error => {
  console.error(`DSH mobile engine startup failed: ${error.message}`);
  process.exitCode = 1;
});
