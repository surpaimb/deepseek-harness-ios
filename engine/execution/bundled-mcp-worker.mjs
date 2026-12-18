import fs from 'node:fs';
import fsPromises from 'node:fs/promises';
import { registerHooks, syncBuiltinESMExports } from 'node:module';
import net from 'node:net';
import { workerData } from 'node:worker_threads';
import { blockNetworkAndProcesses } from './offline-worker-guard.mjs';

const library = new URL('../MCPStdio/node_modules/', import.meta.url);
const entry = 'file:///dsh-approved-mcp-server.mjs';
const modules = new Map([
  ['@modelcontextprotocol/server', new URL('@modelcontextprotocol/server/dist/index.mjs', library).href],
  ['@modelcontextprotocol/server/stdio', new URL('@modelcontextprotocol/server/dist/stdio.mjs', library).href],
  ['zod', new URL('zod/index.js', library).href],
]);
await Promise.all([...modules.values()].map(url => import(url)));

function blocked() { throw new Error('This app-bundled MCP program only accepts explicit tool arguments'); }
blockNetworkAndProcesses();
net.Server.prototype.listen = blocked;
globalThis.WebSocket = undefined;
for (const key of Object.keys(fsPromises)) if (typeof fsPromises[key] === 'function') fsPromises[key] = blocked;
for (const key of Object.keys(fs)) if (typeof fs[key] === 'function' && !/^[A-Z]/.test(key)) fs[key] = blocked;
syncBuiltinESMExports();

registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === entry && context.parentURL === import.meta.url) return { url: entry, shortCircuit: true };
    if (context.parentURL !== entry) return nextResolve(specifier, context);
    const url = modules.get(specifier);
    if (url) return { url, shortCircuit: true };
    return blocked();
  },
  load(url, context, nextLoad) {
    if (url === entry) return { format: 'module', source: workerData.source, shortCircuit: true };
    return nextLoad(url, context);
  },
});
await import(entry);
