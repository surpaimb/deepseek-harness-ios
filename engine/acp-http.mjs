import { randomUUID } from 'node:crypto';

const maximumFrameBytes = 16 * 1024 * 1024;
const heartbeatMilliseconds = 15_000;

function respond(response, status, message) {
  const headers = { 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' };
  if (message) headers['Content-Type'] = 'application/json';
  response.writeHead(status, headers);
  response.end(message ? JSON.stringify({ error: message }) : undefined);
}

async function readFrame(request) {
  const chunks = [];
  let length = 0;
  for await (const chunk of request) {
    length += chunk.length;
    if (length <= maximumFrameBytes) chunks.push(chunk);
  }
  if (length > maximumFrameBytes) throw new Error('ACP message exceeds the request limit');
  const frame = JSON.parse(Buffer.concat(chunks).toString('utf8'));
  if (!frame || Array.isArray(frame) || typeof frame !== 'object' || frame.jsonrpc !== '2.0' ||
      ('method' in frame && typeof frame.method !== 'string') ||
      ('id' in frame && typeof frame.id !== 'string' && !Number.isFinite(frame.id))) {
    throw new Error('Expected one ACP JSON-RPC 2.0 message');
  }
  return frame;
}

// One authenticated wire per runtime. The official ACP service still interprets
// the messages, owns sessions, and produces standard replies and notifications.
export class AcpHttpChannel {
  #runtime;
  #active;

  constructor(runtime) {
    this.#runtime = runtime;
  }

  async open(response) {
    if (this.#active?.closing) await this.#active.closing.catch(() => {});
    if (this.#active) {
      respond(response, 409, 'An ACP stream is already open');
      return;
    }
    const state = { id: randomUUID(), response, opening: this.#runtime.openAcp() };
    this.#active = state;
    response.once('close', () => {
      this.#disconnect(state).catch(() => {});
    });
    try {
      state.bridge = await state.opening;
      if (state.closing || response.destroyed) return;
      response.writeHead(200, {
        'Content-Type': 'application/x-ndjson; charset=utf-8',
        'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff',
        'DSH-ACP-Connection': state.id,
      });
      response.flushHeaders();
      state.bridge.output.once('error', () => response.destroy());
      state.bridge.output.once('close', () => this.#disconnect(state).catch(() => {}));
      state.bridge.output.pipe(response);
      state.heartbeat = setInterval(() => {
        if (!response.destroyed && !response.writableNeedDrain) response.write('\n');
      }, heartbeatMilliseconds);
    } catch {
      if (!response.destroyed) respond(response, 409, 'Initialize the runtime before connecting via ACP');
    }
  }

  async submit(request, response) {
    const state = this.#active;
    if (!state?.bridge || state.closing || request.headers['dsh-acp-connection'] !== state.id) {
      respond(response, 409, 'The ACP connection is missing or has closed');
      return;
    }
    let frame;
    try {
      frame = await readFrame(request);
    } catch {
      respond(response, 400, 'Expected one ACP JSON-RPC 2.0 message within the request limit');
      return;
    }
    let stream = state.bridge.input;
    try {
      frame = await this.#runtime.prepareAcpFrame(frame);
    } catch (error) {
      if (!Object.hasOwn(frame, 'id')) {
        respond(response, 400, error.message);
        return;
      }
      frame = { jsonrpc: '2.0', id: frame.id, error: { code: -32602, message: error.message } };
      stream = state.bridge.output;
    }
    if (state.closing) {
      respond(response, 409, 'The ACP stream closed');
      return;
    }
    await new Promise((resolve, reject) => {
      stream.write(`${JSON.stringify(frame)}\n`, error => error ? reject(error) : resolve());
    });
    respond(response, 204);
  }

  close() {
    return this.#active ? this.#disconnect(this.#active) : Promise.resolve();
  }

  #disconnect(state) {
    return state.closing ??= (async () => {
      clearInterval(state.heartbeat);
      if (!state.response.writableEnded) state.response.end();
      try {
        const bridge = await state.opening.catch(() => undefined);
        await bridge?.close();
      } finally {
        if (this.#active === state) this.#active = undefined;
      }
    })();
  }
}
