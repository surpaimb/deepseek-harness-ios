import { randomUUID } from 'node:crypto';

const heartbeatMs = 15_000;
const replyTimeoutMs = 5 * 60_000;
const maxBufferedBytes = 2 * 1024 * 1024;

export class MobileTransport {
  #subscribers = new Set();
  #pending = new Map();
  #closed = false;

  #write(response, frame) {
    if (response.destroyed || response.writableEnded) return;
    if (response.writableLength >= maxBufferedBytes) return response.destroy();
    response.write(`data: ${JSON.stringify(frame)}\n\n`);
  }

  #publish(frame) {
    for (const response of this.#subscribers) this.#write(response, frame);
  }

  subscribe(response) {
    if (this.#closed) return response.writeHead(503).end();
    response.writeHead(200, {
      'Content-Type': 'text/event-stream', 'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
    });
    response.flushHeaders();
    this.#subscribers.add(response);
    response.write(': ready\n\n');
    const heartbeat = setInterval(() => {
      if (!response.destroyed && !response.writableEnded && response.writableLength < maxBufferedBytes) {
        response.write(': heartbeat\n\n');
      }
    }, heartbeatMs);
    response.once('close', () => {
      clearInterval(heartbeat);
      this.#subscribers.delete(response);
    });
    for (const { frame } of this.#pending.values()) this.#write(response, frame);
  }

  notify(method, params) {
    this.#publish({ method, params });
  }

  async request(method, params, signal) {
    signal?.throwIfAborted();
    if (this.#closed) throw new Error('Runtime is closing');
    const id = randomUUID();
    const frame = { id, method, params };
    const reply = Promise.withResolvers();
    const cancel = error => {
      if (method === 'tool/execute') {
        this.notify('tool.cancelled', { requestId: id, sessionId: params.sessionId, callId: params.callId });
      } else if (method === 'ptc/execute') {
        this.notify('ptc/cancelled', { requestId: id, bridgeId: params.bridgeId, runId: params.runId });
      }
      reply.reject(error);
    };
    const stop = () => cancel(signal.reason);
    const timeout = setTimeout(() => cancel(new Error('Host response timed out')), replyTimeoutMs);
    signal?.addEventListener('abort', stop, { once: true });
    this.#pending.set(id, { ...reply, frame });
    this.#publish(frame);
    try {
      return await reply.promise;
    } finally {
      clearTimeout(timeout);
      signal?.removeEventListener('abort', stop);
      this.#pending.delete(id);
    }
  }

  reply({ requestId, result }) {
    const request = this.#pending.get(requestId);
    if (!request) throw new Error('Host request has expired or was already answered');
    this.#pending.delete(requestId);
    request.resolve(result);
    return {};
  }

  close() {
    this.#closed = true;
    for (const response of this.#subscribers) response.end();
    this.#subscribers.clear();
    for (const request of this.#pending.values()) request.reject(new Error('Runtime is closing'));
    this.#pending.clear();
  }
}
