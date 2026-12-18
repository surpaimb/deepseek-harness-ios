import { randomBytes, timingSafeEqual } from 'node:crypto';
import { mkdir } from 'node:fs/promises';
import { join } from 'node:path';
import { AcpHttpChannel } from './acp-http.mjs';
import { createRuntime } from './runtime.mjs';
import { MobileTransport } from './transport.mjs';
import { canonicalDirectory, contains } from './workspace.mjs';

export function matchesBearer(auth, expected) {
  return auth.length === expected.length && timingSafeEqual(auth, expected);
}

export async function createHttpRuntime(dataDirectory) {
  const transport = new MobileTransport();
  const runtime = await createRuntime(dataDirectory, transport);
  const acp = new AcpHttpChannel(runtime);
  const requests = new Set();
  let closing;
  return {
    transport,
    acp,
    async dispatch(method, params) {
      if (closing) throw new Error('Runtime is closing');
      const request = runtime.dispatch(method, params);
      requests.add(request);
      try {
        return await request;
      } finally {
        requests.delete(request);
      }
    },
    close() {
      return closing ??= (async () => {
        transport.close();
        try {
          try {
            await acp.close();
          } finally {
            await runtime.close();
          }
        } finally {
          await Promise.allSettled(requests);
        }
      })();
    },
  };
}

const scopePattern = /^[a-z0-9][a-z0-9_-]{0,127}$/;
const leasePattern = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;

export class RuntimeScopes {
  #dataDirectory;
  #active;

  constructor(dataDirectory) {
    this.#dataDirectory = dataDirectory;
  }

  authorize(auth) {
    const state = this.#active;
    if (state?.connection && !state.closing && matchesBearer(auth, state.auth)) return state.connection;
  }

  async open({ scopeId, leaseId, configuration }) {
    if (typeof scopeId !== 'string' || !scopePattern.test(scopeId) ||
        typeof leaseId !== 'string' || !leasePattern.test(leaseId) ||
        !configuration || typeof configuration !== 'object' || Array.isArray(configuration)) {
      throw new Error('Invalid runtime scope configuration');
    }
    if (this.#active) throw new Error('Close the active runtime scope before opening another');

    const token = randomBytes(32).toString('base64url');
    const state = { leaseId, auth: Buffer.from(`Bearer ${token}`) };
    this.#active = state;
    state.opening = this.#open(scopeId, configuration);
    try {
      const connection = await state.opening;
      if (state.closing) throw new Error('Runtime scope is closing');
      state.connection = connection;
      return { token };
    } catch (error) {
      if (!state.closing) this.#active = undefined;
      throw error;
    }
  }

  async #open(scopeId, configuration) {
    const workspace = await canonicalDirectory(configuration.cwd);
    if (contains(workspace, this.#dataDirectory) || contains(this.#dataDirectory, workspace)) {
      throw new Error('Workspace must be outside the private runtime directory');
    }
    const accounts = join(this.#dataDirectory, 'accounts');
    await mkdir(accounts, { recursive: true, mode: 0o700 });
    if (await canonicalDirectory(accounts) !== accounts) throw new Error('Invalid private runtime directory');
    const path = join(accounts, scopeId);
    await mkdir(path, { recursive: true, mode: 0o700 });
    if (await canonicalDirectory(path) !== path) throw new Error('Invalid private runtime directory');

    const connection = await createHttpRuntime(path);
    try {
      await connection.dispatch('initialize', { ...configuration, cwd: workspace });
      return connection;
    } catch (error) {
      await connection.close();
      throw error;
    }
  }

  async close(leaseId = this.#active?.leaseId) {
    const state = this.#active;
    if (!state || state.leaseId !== leaseId) return {};
    // Stop admitting requests before awaiting initialization or teardown.
    state.closing ??= (async () => {
      const connection = await state.opening.catch(() => undefined);
      await connection?.close();
      this.#active = undefined;
    })();
    await state.closing;
    return {};
  }
}
