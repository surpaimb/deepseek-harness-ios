import { createHash, randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { createServer, validateHeaderName, validateHeaderValue } from 'node:http';
import { request as requestTLS } from 'node:https';

export const mcpToolLoadingKey = 'com.deepseek.dsh-ios/toolLoading';

const clientProtocolHeaders = ['accept', 'content-type', 'last-event-id', 'mcp-protocol-version', 'mcp-session-id'];
const responseProtocolHeaders = ['content-type', 'content-encoding', 'mcp-protocol-version', 'mcp-session-id', 'retry-after'];

const reservedHeaders = new Set([
  'host', 'connection', 'content-length', 'transfer-encoding', 'upgrade',
  'keep-alive', 'te', 'trailer', 'proxy-authorization', 'proxy-authenticate',
  ...clientProtocolHeaders,
]);

export function canonicalEndpoint(value) {
  // The URL parser normalizes empty credentials away, so check the raw
  // authority as well. A fragment can never reach the MCP server.
  const authority = typeof value === 'string' ? /^https:\/\/([^/?#]+)/i.exec(value)?.[1] : undefined;
  if (!authority || authority.includes('@') || /[\x00-\x20\x7f\\#]/.test(value)) {
    throw new Error('MCP endpoints must be absolute HTTPS URLs without credentials or fragments');
  }
  try {
    return new URL(value).href;
  } catch {
    throw new Error('MCP endpoint is not a valid HTTPS URL');
  }
}

function isRecord(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function copyHeaders(headers) {
  if (!Array.isArray(headers)) throw new Error('MCP headers must be an array');
  const seen = new Set();
  return headers.map(header => {
    if (!isRecord(header) || typeof header.name !== 'string' || typeof header.value !== 'string') {
      throw new Error('MCP headers must contain string names and values');
    }
    const { name, value } = header;
    try {
      validateHeaderName(name);
      validateHeaderValue(name, value);
    } catch {
      throw new Error('MCP header name or value is invalid');
    }
    const key = name.toLowerCase();
    if (seen.has(key)) throw new Error('MCP header names must be unique');
    if (reservedHeaders.has(key)) throw new Error('MCP headers may not override HTTP routing or framing, or MCP protocol fields');
    seen.add(key);
    return { name, value };
  });
}

/** Authorize exact HTTPS endpoints before creating their app-private relay routes. */
export function compileAcpMcpPolicy(allowedURLs = [], bundled = new Map()) {
  if (!Array.isArray(allowedURLs)) throw new Error('Allowed MCP endpoints must be an array');
  const allowed = new Set(allowedURLs.map(canonicalEndpoint));
  return function validateAcpMcpServers(inputServers = []) {
    if (!Array.isArray(inputServers)) throw new Error('ACP mcpServers must be an array');
    return inputServers.map(server => {
      if (!isRecord(server)) throw new Error('ACP MCP supports only HTTP transport with a configured HTTPS endpoint or approved bundled stdio');
      if (typeof server.name !== 'string' || !server.name.trim() || /[\x00-\x1f\x7f]/.test(server.name)) {
        throw new Error('MCP server name is invalid');
      }
      const metadata = server._meta;
      const mode = isRecord(metadata) && Object.hasOwn(metadata, mcpToolLoadingKey) ? metadata[mcpToolLoadingKey] : 'eager';
      if (mode !== 'eager' && mode !== 'on-demand') throw new Error('Choose eager or on-demand MCP tool loading');
      const toolLoading = mode === 'on-demand' ? { _meta: { [mcpToolLoadingKey]: mode } } : {};
      if (!Object.hasOwn(server, 'type') && typeof server.command === 'string') {
        const id = /^\/dsh-bundled-mcp\/([a-z0-9][a-z0-9-]{0,31})$/.exec(server.command)?.[1];
        if (id) {
          if (!bundled.has(id)) throw new Error('Bundled MCP program is not approved by the host');
          if (Object.keys(server).some(key => !['name', 'command', 'args', 'env', '_meta'].includes(key)) ||
              !Array.isArray(server.args) || server.args.length || !Array.isArray(server.env) || server.env.length) {
            throw new Error('Bundled MCP declarations must have empty arguments and environment');
          }
          return { name: server.name, program: bundled.get(id), ...toolLoading };
        }
      }
      if (server.type !== 'http') throw new Error('ACP MCP supports only HTTP transport with a configured HTTPS endpoint or approved bundled stdio');
      const url = canonicalEndpoint(server.url);
      if (!allowed.has(url)) throw new Error('MCP endpoint is not configured by the host');
      return { type: 'http', name: server.name, url, headers: copyHeaders(server.headers), ...toolLoading };
    });
  };
}

function forwardedHeaders(input, allowed) {
  return Object.fromEntries(allowed.flatMap(name => typeof input[name] === 'string' ? [[name, input[name]]] : []));
}

function reject(response, status, message) {
  if (response.destroyed) return;
  if (response.headersSent) {
    response.destroy();
    return;
  }
  response.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
  response.end(JSON.stringify({ error: message }));
}

/** Forward stock DSH Streamable HTTP to the authorized URL over verified TLS without following redirects. */
export class AcpMcpRelay {
  #server = createServer({ headersTimeout: 10_000, requestTimeout: 30_000 }, (request, response) => {
    try {
      this.#forward(request, response);
    } catch {
      reject(response, 502, 'Cannot reach the approved MCP endpoint over HTTPS');
    }
  });
  #registrations = new Map();
  #routes = new Map();
  #requests = new Set();
  #opening;
  #closing;

  async connect(servers) {
    if (servers.length === 0) return [];
    if (this.#closing) throw new Error('MCP authorization changed; reopen the ACP connection');
    if (!this.#opening) {
      this.#opening = once(this.#server, 'listening');
      this.#server.listen(0, '127.0.0.1');
    }
    await this.#opening;
    if (this.#closing) throw new Error('MCP authorization changed; reopen the ACP connection');
    const { port } = this.#server.address();
    return servers.map(server => {
      const headers = Object.fromEntries(server.headers.map(({ name, value }) => [name.toLowerCase(), value]).sort());
      const identity = createHash('sha256').update(JSON.stringify([server.url, headers])).digest('hex');
      let route = this.#registrations.get(identity);
      if (!route) {
        if (this.#registrations.size >= 128) throw new Error('Reopen ACP before configuring more MCP servers');
        route = `/${randomBytes(32).toString('hex')}`;
        this.#registrations.set(identity, route);
        this.#routes.set(route, { url: server.url, headers });
      }
      return { type: 'http', name: server.name, url: `http://127.0.0.1:${port}${route}`, headers: [] };
    });
  }

  #forward(request, response) {
    const target = this.#routes.get(request.url);
    if (!target || this.#closing) return reject(response, 404, 'MCP route is unavailable');
    if (!['GET', 'POST', 'DELETE'].includes(request.method)) return reject(response, 405, 'Unsupported MCP method');
    const headers = { ...forwardedHeaders(request.headers, clientProtocolHeaders), ...target.headers };
    const outbound = requestTLS(target.url, { method: request.method, headers, agent: false, rejectUnauthorized: true }, incoming => {
      if (incoming.statusCode >= 300 && incoming.statusCode < 400) {
        incoming.destroy();
        reject(response, 502, 'MCP endpoint redirects are disabled');
        return;
      }
      if (response.destroyed) {
        incoming.destroy();
        return;
      }
      response.writeHead(incoming.statusCode, {
        ...forwardedHeaders(incoming.headers, responseProtocolHeaders), 'Cache-Control': 'no-store',
      });
      incoming.on('error', () => reject(response, 502, 'MCP endpoint response was interrupted'));
      incoming.pipe(response);
    });
    this.#requests.add(outbound);
    outbound.once('close', () => this.#requests.delete(outbound));
    outbound.once('error', () => reject(response, 502, 'Cannot reach the approved MCP endpoint over HTTPS'));
    response.once('close', () => outbound.destroy());
    request.on('error', () => outbound.destroy());
    request.pipe(outbound);
  }

  close() {
    if (this.#closing) return this.#closing;
    // Remove admissions and abort outbound work before awaiting socket teardown.
    this.#routes.clear();
    this.#registrations.clear();
    for (const outbound of this.#requests) outbound.destroy();
    this.#closing = (async () => {
      await this.#opening?.catch(() => {});
      if (!this.#server.listening) return;
      const closed = new Promise(resolve => this.#server.close(resolve));
      this.#server.closeAllConnections();
      await closed;
    })();
    return this.#closing;
  }
}
