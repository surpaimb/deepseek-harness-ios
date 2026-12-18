import { Context } from '@deepseek-ai/cordis';
import fs from 'node:fs';
import fsPromises from 'node:fs/promises';
import net from 'node:net';
import { createRequire, registerHooks, syncBuiltinESMExports } from 'node:module';
import { pathToFileURL } from 'node:url';
import { parentPort, workerData } from 'node:worker_threads';
import { contains } from '../workspace.mjs';
import { blockNetworkAndProcesses } from './offline-worker-guard.mjs';
import { imageCanvasServices } from './reviewed-image-canvas.mjs';
import { imageGalleryZIPServices } from './reviewed-image-gallery.mjs';
import { imageInspirationServices } from './reviewed-image-inspiration.mjs';
import { imageStudioServices } from './reviewed-image-studio.mjs';

const { source, name, operation, scratch, sessions, version, images, snapshot, search } = workerData;
const entry = 'file:///dsh-reviewed-plugin.mjs';
const cordis = import.meta.resolve('@deepseek-ai/cordis');
const approvedImports = new Set(['node:fs/promises', 'node:path', 'node:zlib', 'node:os']);
const redirects = new Map([['@deepseek-ai/cordis', cordis]]);
const inMemoryModules = new Map([[entry, Buffer.from(source)]]);
const blocked = () => { throw new Error('This reviewed plug-in only receives a read-only host snapshot'); };

async function allowImageStudioImports() {
  // Schemastery is already locked as a direct dependency of this staged DSH service.
  const fromDSH = createRequire(import.meta.resolve('@deepseek-ai/dsh-sdk-jsonrpc-server'));
  const schema = pathToFileURL(fromDSH.resolve('@deepseek-ai/schemastery')).href;
  await import(schema);
  redirects.set('@deepseek-ai/schemastery', schema);
  for (const name of ['node:crypto', 'node:http', 'node:https', 'node:net']) approvedImports.add(name);

  const metadata = 'file:///dsh-reviewed-package-meta.mjs';
  // The published server bundle reads its own version once. Supply only that field from its verified metadata.
  inMemoryModules.set(metadata, `export function createRequire(url) {
    if (url !== ${JSON.stringify(entry)}) throw new Error('Module access unavailable');
    return path => {
      if (path !== '../package.json') throw new Error('Module access unavailable');
      return { version: ${JSON.stringify(version)} };
    };
  }`);
  redirects.set('node:module', metadata);
  const dns = 'file:///dsh-reviewed-closed-dns.mjs';
  inMemoryModules.set(dns, `export function lookup() { throw new Error('DNS access unavailable'); }`);
  redirects.set('node:dns/promises', dns);
}

function restrictBuiltins() {
  blockNetworkAndProcesses();
  net.Server.prototype.listen = blocked;
  const readStat = fsPromises.stat;
  for (const key of Object.keys(fsPromises)) if (typeof fsPromises[key] === 'function') fsPromises[key] = blocked;
  fsPromises.stat = async (path, options) => {
    if (typeof path !== 'string' || !contains(scratch, path)) return blocked();
    return readStat(path, options);
  };
  for (const key of Object.keys(fs)) if (typeof fs[key] === 'function' && !/^[A-Z]/.test(key)) fs[key] = blocked;
  syncBuiltinESMExports();
}

function installModuleHooks() {
  return registerHooks({
    resolve(specifier, context, nextResolve) {
      if (specifier === entry && context.parentURL === import.meta.url) return { url: entry, shortCircuit: true };
      if (context.parentURL !== entry) return nextResolve(specifier, context);
      const redirected = redirects.get(specifier);
      if (redirected) return { url: redirected, shortCircuit: true };
      if (!approvedImports.has(specifier)) return blocked();
      return nextResolve(specifier, context);
    },
    load(url, context, nextLoad) {
      if (inMemoryModules.has(url)) return { format: 'module', source: inMemoryModules.get(url), shortCircuit: true };
      return nextLoad(url, context);
    },
  });
}

function sessionTrashServices(context, sessions) {
  const operationPath = '/api/dsh-session-delete-api/list';
  const workspaceID = 'mobile-workspace';
  const workspace = { id: workspaceID, path: scratch, sessionIds: [] };
  const entries = new Map(sessions.map(session => [session.sessionId, {
    id: session.sessionId, sessionId: session.sessionId, projectDir: workspaceID, workspaceId: workspaceID,
    wasArchived: false, deletedAt: session.createdAt, title: '', sizeBytes: 0,
  }]));
  let read;
  context.provide('workspaceRegistry', {
    list: () => [workspace], get: id => id === workspaceID ? workspace : undefined,
  });
  context.provide('storageDomain', {
    async open(spec) {
      if (spec.name !== 'xrn1997_session_delete_trash') return blocked();
      return {
        table(name) {
          if (name !== 'entries') return blocked();
          return { entries: () => entries.entries() };
        },
        async close() {},
      };
    },
  });
  context.provide('connection', { fetch: {
    register(route) {
      // No server is mounted and only this exact read handler is ever retained.
      if (route.path !== operationPath) return async () => {};
      if (read || route.methods?.length !== 1 || route.methods[0] !== 'GET') return blocked();
      read = route.fetch;
      return async () => { read = undefined; };
    },
  } });
  return async () => {
    if (typeof read !== 'function') throw new Error('The reviewed package did not register its approved operation');
    const response = await read(new Request(`http://127.0.0.1${operationPath}`));
    if (!response.ok) throw new Error('The reviewed plug-in rejected its read-only snapshot');
    const payload = await response.text();
    if (Buffer.byteLength(payload) > 256 * 1024) throw new Error('The reviewed plug-in output exceeded its limit');
    const result = JSON.parse(payload);
    if (!result?.ok || !Array.isArray(result.value) || result.value.length !== entries.size) {
      throw new Error('The reviewed plug-in returned an invalid trash view');
    }
    // Keep the mobile model's real metadata. Desktop removal sizes and timestamps are not available here.
    const source = new Map(sessions.map(session => [session.sessionId, session]));
    const listed = result.value.map(row => source.get(row.sessionId));
    if (listed.some(row => row === undefined) || new Set(listed).size !== source.size) {
      throw new Error('The reviewed plug-in returned a session outside its snapshot');
    }
    return listed;
  };
}

const imageOperations = new Map([
  ['image-studio-capabilities', imageStudioServices],
  ['image-gallery-zip', context => imageGalleryZIPServices(context, images)],
  ['image-canvas', context => imageCanvasServices(context, snapshot)],
  ['image-inspiration', context => imageInspirationServices(context, search)],
]);
const imageStudio = imageOperations.get(operation);
if (imageStudio) await allowImageStudioImports();
else if (operation !== 'session-trash-list') throw new Error('Unknown reviewed plug-in operation');
restrictBuiltins();
const context = new Context();
const approved = imageStudio ? imageStudio(context) : sessionTrashServices(context, sessions);
const dependencies = imageStudio ? 'tools,attachments,credentials' : 'workspaceRegistry,storageDomain,connection';
const hooks = installModuleHooks();
let result;
try {
  const plugin = await import(entry);
  if (plugin.name !== name || typeof plugin.apply !== 'function' ||
      !Array.isArray(plugin.inject) || plugin.inject.join(',') !== dependencies) {
    throw new Error('The reviewed plug-in does not match the approved Cordis service contract');
  }
  await context.plugin(plugin, imageStudio ? { requireHostAdmission: true, requestCachePrune: false } : undefined);
  result = await approved();
} finally {
  try { await context.fiber.dispose(); }
  finally { hooks.deregister(); }
}
parentPort.postMessage(result);
