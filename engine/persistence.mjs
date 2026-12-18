import { createHash, randomUUID } from 'node:crypto';
import { constants } from 'node:fs';
import { lstat, mkdir, open, readdir, realpath, rename, unlink } from 'node:fs/promises';
import { isAbsolute, join } from 'node:path';
import {
  SessionPersistence, SessionPersistenceRevision, SessionAlreadyExistsError,
  SessionAlreadyOwnedError, SessionHandleClosedError, SessionPersistenceNotFoundError,
  SessionReadOnlyError, assertContiguous, assertStoredId, assertVersion,
  materializeAppendBatch, materializeCreateHeader, validateStoredEvents,
} from '@deepseek-ai/dsh-session-persistence';
import { journalImages, keepReferencedImages } from './mobile-attachments.mjs';

const suffix = '.session.json';
const purgeMarkerPrefix = Buffer.from('{"purged":');
export const portableSessionFormat = 'dsh-ios-session';

export function validateSessionId(id) {
  if (typeof id !== 'string' || !/^[a-zA-Z0-9_-]{1,128}$/.test(id)) {
    throw new Error('Invalid session identity');
  }
  return id;
}

async function missingIsUndefined(operation) {
  try { return await operation; }
  catch (error) {
    if (error.code === 'ENOENT') return undefined;
    throw error;
  }
}

async function syncDirectory(directory) {
  // Keep the same durability contract as journal publication on iOS.
  if (process.platform !== 'linux') return;
  const descriptor = await open(directory, 'r');
  try { await descriptor.sync(); }
  finally { await descriptor.close(); }
}

// One application-owned Node thread owns this backend. Every visible file is a
// complete session snapshot, so terminating during publication leaves a valid prefix.
class MobileFileStore {
  #cleaningImages = false;
  #owners = new Map();
  #removeImages;
  #rebaseWorkspace;
  #root;
  #trash;
  #workspace;

  constructor(root, workspace, removeImages, rebaseWorkspace) {
    this.#root = root;
    this.#trash = join(root, 'trash');
    this.#workspace = workspace;
    this.#removeImages = removeImages;
    this.#rebaseWorkspace = rebaseWorkspace;
  }

  #path(id, trashed = false) {
    return join(trashed ? this.#trash : this.#root, `${validateSessionId(id)}${suffix}`);
  }

  async #load(id, { trashed = false, markerOnly = false, forWrite = false } = {}) {
    const file = await missingIsUndefined(open(this.#path(id, trashed),
      constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK));
    if (!file) return undefined;
    let encoded;
    try {
      const entry = await file.stat();
      if (!entry.isFile() || entry.nlink !== 1) throw new Error('Expected a private regular session journal');
      if (markerOnly) {
        const prefix = Buffer.alloc(purgeMarkerPrefix.length);
        const { bytesRead } = await file.read(prefix, 0, prefix.length, 0);
        if (bytesRead !== prefix.length || !prefix.equals(purgeMarkerPrefix)) return undefined;
      }
      encoded = await file.readFile('utf8');
    } finally {
      await file.close();
    }
    const snapshot = JSON.parse(encoded);
    if (Object.hasOwn(snapshot, 'purged')) {
      const { pendingImages } = snapshot;
      const hasPendingImages = Object.hasOwn(snapshot, 'pendingImages');
      if (!trashed || snapshot.purged !== id || Object.keys(snapshot).length !== (hasPendingImages ? 3 : 2) ||
          typeof snapshot.scopeKey !== 'string' || !/^[0-9a-f]{64}$/.test(snapshot.scopeKey) ||
          (hasPendingImages && (!Array.isArray(pendingImages) || pendingImages.length === 0 ||
            pendingImages.some(image => typeof image !== 'string' || !/^[0-9a-f]{64}$/.test(image)) ||
            new Set(pendingImages).size !== pendingImages.length))) {
        throw new Error('Invalid removed session marker');
      }
      return snapshot;
    }
    const { header, events, inheritedEventCount, workspace } = snapshot;
    assertStoredId(id, header);
    assertVersion(header);
    assertContiguous(id, events, 0);
    if (!Number.isSafeInteger(inheritedEventCount) || inheritedEventCount < 0 ||
        inheritedEventCount > events.length || (!header.isSeeded && inheritedEventCount !== 0)) {
      throw new Error('Invalid inherited session event count');
    }
    if (workspace !== undefined && (typeof workspace !== 'string' || !isAbsolute(workspace))) {
      throw new Error('Invalid stored session workspace');
    }
    return this.#rebaseWorkspace({ header: materializeCreateHeader(header), inheritedEventCount, workspace,
      events: validateStoredEvents(header, events).map(event => event.type === 'working-directory/change'
        ? { ...event, type: 'workspace-root/change', data: { cwd: event.data.cwd } } : event) }, forWrite);
  }

  async #trashDirectory(create = false) {
    const root = await missingIsUndefined(realpath(this.#root));
    if (!root) return false;
    if (root !== this.#root) throw new Error('Invalid private session directory');
    if (create) await mkdir(this.#trash, { recursive: true, mode: 0o700 });
    const directory = await missingIsUndefined(realpath(this.#trash));
    if (!directory) return false;
    if (directory !== this.#trash || !(await lstat(directory)).isDirectory()) {
      throw new Error('Invalid private session trash directory');
    }
    return true;
  }

  async #refuseTrashedIdentity(id) {
    if (await this.#trashDirectory() && await missingIsUndefined(lstat(this.#path(id, true)))) {
      if ((await this.#load(id, { trashed: true }))?.purged) throw new Error('This session was permanently deleted');
      throw new Error('Restore this session from the trash before using its identity');
    }
  }

  async #write(id, value, trashed = false) {
    const directory = trashed ? this.#trash : this.#root;
    await mkdir(directory, { recursive: true, mode: 0o700 });
    const target = this.#path(id, trashed);
    const temporary = `${target}.${randomUUID()}.tmp`;
    try {
      const file = await open(temporary, 'wx', 0o600);
      try {
        await file.writeFile(JSON.stringify(value));
        await file.sync();
      } finally {
        await file.close();
      }
      await rename(temporary, target);
      await syncDirectory(directory);
    } finally {
      await unlink(temporary).catch(error => { if (error.code !== 'ENOENT') throw error; });
    }
  }

  async create(header, { signal, inheritedEventCount = 0, parentSource } = {}) {
    const id = validateSessionId(header.id);
    assertVersion(header);
    if (!Number.isSafeInteger(inheritedEventCount) || inheritedEventCount < 0 ||
        (!header.isSeeded && inheritedEventCount !== 0)) {
      throw new Error('Invalid inherited session event count');
    }
    return this.#acquire(id, async () => {
      await this.#refuseTrashedIdentity(id);
      if (await this.#load(id)) throw new SessionAlreadyExistsError(id);
      signal?.throwIfAborted();
      const source = parentSource?.events ?? [];
      if (parentSource && (!Number.isSafeInteger(parentSource.endSeq) || parentSource.endSeq < 0 ||
          parentSource.endSeq > source.length || (header.isSeeded && parentSource.endSeq !== inheritedEventCount))) {
        throw new Error('Invalid parent session prefix');
      }
      if (parentSource) validateSessionId(parentSource.sessionId);
      assertContiguous(id, source, 0);
      const value = { header: materializeCreateHeader(header), inheritedEventCount,
        workspace: this.#workspace(), events: validateStoredEvents(header, source) };
      if (inheritedEventCount <= value.events.length) await this.#write(id, value);
      return value;
    });
  }

  async open(id, access, { signal } = {}) {
    const load = async () => {
      signal?.throwIfAborted();
      const value = await this.#load(id, { forWrite: access === 'write' });
      if (!value) throw new SessionPersistenceNotFoundError(id);
      return value;
    };
    if (access === 'write') return this.#acquire(id, load);
    if (access !== 'read') throw new Error('Invalid session access');
    return this.#handle(id, access, await load());
  }

  async #acquire(id, load) {
    if (this.#cleaningImages) throw new Error('Session attachment cleanup is in progress');
    if (this.#owners.has(id)) throw new SessionAlreadyOwnedError(id);
    this.#owners.set(id, undefined);
    try {
      const handle = this.#handle(id, 'write', await load());
      this.#owners.set(id, handle);
      return handle;
    } catch (error) {
      this.#owners.delete(id);
      throw error;
    }
  }

  #handle(id, access, initial) {
    let current = initial;
    let pending = Promise.resolve();
    let closing;
    let failure;
    const check = (signal, operation) => {
      if (closing) throw new SessionHandleClosedError(id, operation);
      if (operation !== 'read' && access !== 'write') throw new SessionReadOnlyError(id, operation);
      signal?.throwIfAborted();
    };
    return {
      id, access, header: current.header, inheritedEventCount: current.inheritedEventCount,
      read: async (offset = 0, length, { signal } = {}) => {
        check(signal, 'read');
        const value = access === 'write' ? current : await this.#load(id);
        if (!value) throw new SessionPersistenceNotFoundError(id);
        const end = length === undefined ? undefined : offset + length;
        return { eventState: 'detached', events: structuredClone(value.events.slice(offset, end)) };
      },
      append: async (events, { signal } = {}) => {
        check(signal, 'append');
        const batch = materializeAppendBatch(events);
        const write = pending.then(async () => {
          if (failure) throw failure;
          signal?.throwIfAborted();
          if (batch.length === 0) return;
          assertContiguous(id, batch, current.events.length);
          const next = { ...current, events: current.events.concat(batch) };
          try {
            await this.#write(id, next);
          } catch (error) {
            failure = error;
            throw error;
          }
          current = next;
        });
        pending = write.catch(() => {});
        await write;
      },
      flush: async ({ signal } = {}) => {
        check(signal, 'flush');
        await pending;
        if (failure) throw failure;
      },
      close: () => closing ??= pending.then(() => {
        if (failure) throw failure;
      }).finally(() => { if (access === 'write') this.#owners.delete(id); }),
      [Symbol.asyncDispose]() { return this.close(); },
    };
  }

  async flush() {
    await Promise.all([...this.#owners.values()].map(handle => handle?.flush()));
  }

  async checkpoint(id) {
    await this.#owners.get(id)?.flush();
  }

  async export(id) {
    await this.checkpoint(id);
    const value = await this.#load(id);
    if (!value) throw new SessionPersistenceNotFoundError(id);
    if (value.header.origin === 'subagent') throw new Error('Export a root session');
    const { header, events, inheritedEventCount } = value;
    return { format: portableSessionFormat, version: 1, header, events, inheritedEventCount };
  }

  async import(value, prepareAttachments) {
    const id = validateSessionId(value.header.id);
    const handle = await this.#acquire(id, async () => {
      await this.#refuseTrashedIdentity(id);
      if (await this.#load(id)) throw new SessionAlreadyExistsError(id);
      await prepareAttachments?.();
      const snapshot = { ...value, workspace: this.#workspace() };
      await this.#write(id, snapshot);
      return snapshot;
    });
    await handle.close();
    return { sessionId: id };
  }

  record(sessionId, events) {
    const handle = this.#owners.get(sessionId);
    if (!handle) throw new Error('No writer is open for the live session');
    return handle.append(events);
  }

  async stat(id, { signal } = {}) {
    signal?.throwIfAborted();
    const value = await this.#load(id);
    if (!value) return undefined;
    return { header: value.header, revision: SessionPersistenceRevision(String(value.events.length)),
      eventCount: value.events.length, formatStatus: 'current' };
  }

  async list({ signal } = {}) {
    signal?.throwIfAborted();
    const names = await readdir(this.#root).catch(error => {
      if (error.code === 'ENOENT') return [];
      throw error;
    });
    const entries = [];
    for (const name of names) {
      if (!name.endsWith(suffix)) continue;
      const entry = await this.stat(name.slice(0, -suffix.length), { signal });
      if (entry) entries.push(entry);
    }
    return entries;
  }

  #belongsToWorkspace(snapshot) {
    return snapshot.header.origin !== 'subagent' &&
      (snapshot.workspace ?? snapshot.header.cwd) === this.#workspace();
  }

  async listWorkspaceTrashEntries(trashed) {
    if (trashed && !await this.#trashDirectory()) return [];
    const names = await missingIsUndefined(readdir(trashed ? this.#trash : this.#root)) ?? [];
    const entries = [];
    for (const name of names) {
      if (!name.endsWith(suffix)) continue;
      const id = name.slice(0, -suffix.length);
      const value = await this.#load(id, { trashed });
      if (!value || value.purged || !this.#belongsToWorkspace(value)) continue;
      if (!trashed && this.#owners.has(id)) continue;
      entries.push({ sessionId: value.header.id, createdAt: value.header.createdAt, eventCount: value.events.length });
    }
    return entries.sort((left, right) => right.createdAt - left.createdAt || left.sessionId.localeCompare(right.sessionId));
  }

  async #exclusiveTrashOperation(id, operation) {
    validateSessionId(id);
    if (this.#cleaningImages) throw new Error('Session attachment cleanup is in progress');
    if (this.#owners.has(id)) throw new Error('Close this session before moving it');
    this.#owners.set(id, undefined);
    try {
      const hasTrash = await this.#trashDirectory();
      const active = await this.#load(id);
      const trashed = hasTrash ? await this.#load(id, { trashed: true }) : undefined;
      if (active && trashed) throw new SessionAlreadyExistsError(id);
      return await operation({ active, trashed, hasTrash });
    } finally {
      this.#owners.delete(id);
    }
  }

  async moveSession(id, toTrash, checkReferences) {
    return this.#exclusiveTrashOperation(id, async ({ active, trashed, hasTrash }) => {
      const record = active ?? trashed;
      if (!record || record.purged || !this.#belongsToWorkspace(record)) throw new SessionPersistenceNotFoundError(id);
      if (toTrash ? trashed : active) return { changed: false };
      await checkReferences?.();
      if (toTrash && !hasTrash) await this.#trashDirectory(true);
      await rename(this.#path(id, !toTrash), this.#path(id, toTrash));
      await syncDirectory(this.#trash);
      await syncDirectory(this.#root);
      return { changed: true };
    });
  }

  async *#otherJournals(id) {
    for (const inTrash of [false, true]) {
      const root = inTrash ? this.#trash : this.#root;
      for (const name of await readdir(root)) {
        if (!name.endsWith(suffix) || name === `${id}${suffix}`) continue;
        const candidate = await this.#load(name.slice(0, -suffix.length), { trashed: inTrash });
        if (candidate && !candidate.purged) yield candidate;
      }
    }
  }

  async #finishPendingImages(id, marker) {
    if (!marker.pendingImages) return true;
    // A session can have admitted an image before its next journal publish.
    if (this.#owners.size !== 1) return false;
    this.#cleaningImages = true;
    try {
      const unreferenced = new Set(marker.pendingImages);
      for await (const journal of this.#otherJournals(id)) {
        keepReferencedImages(journal.events, unreferenced);
        if (unreferenced.size === 0) break;
      }
      await this.#removeImages(unreferenced);
      await this.#write(id, { purged: id, scopeKey: marker.scopeKey }, true);
      return true;
    } finally {
      this.#cleaningImages = false;
    }
  }

  async finishPendingPurges() {
    if (!await this.#trashDirectory()) return true;
    let completed = true;
    const scopeKey = createHash('sha256').update(this.#workspace()).digest('hex');
    for (const name of await readdir(this.#trash)) {
      if (!name.endsWith(suffix)) continue;
      const id = name.slice(0, -suffix.length);
      const marker = await this.#load(id, { trashed: true, markerOnly: true });
      if (marker?.scopeKey !== scopeKey || !marker.pendingImages) continue;
      const cleaned = await this.#exclusiveTrashOperation(id, ({ trashed }) =>
        trashed?.scopeKey === scopeKey ? this.#finishPendingImages(id, trashed) : true).catch(() => false);
      if (!cleaned) completed = false;
    }
    return completed;
  }

  async purgeSession(id, expectedEventCount, checkReferences) {
    return this.#exclusiveTrashOperation(id, async ({ active, trashed }) => {
      if (active && this.#belongsToWorkspace(active)) throw new Error('Move this session to the trash before deleting it');
      if (!trashed) throw new SessionPersistenceNotFoundError(id);
      const scopeKey = createHash('sha256').update(this.#workspace()).digest('hex');
      if (trashed.purged) {
        if (trashed.scopeKey !== scopeKey) throw new SessionPersistenceNotFoundError(id);
        const cleaned = await this.#finishPendingImages(id, trashed).catch(() => false);
        return cleaned ? { changed: false } : { changed: false, attachmentCleanupPending: true };
      }
      if (!this.#belongsToWorkspace(trashed)) throw new SessionPersistenceNotFoundError(id);
      if (expectedEventCount !== undefined && trashed.events.length !== expectedEventCount) {
        throw new Error('The session changed. Refresh the trash and confirm again');
      }
      await checkReferences();
      for await (const candidate of this.#otherJournals(id)) {
        if (candidate.header.origin === 'subagent' && candidate.header.parentSession === id) {
          throw new Error('This session has retained child sessions and can only be restored');
        }
      }
      const images = [...journalImages(trashed.events).keys()];
      const marker = { purged: id, scopeKey, ...(images.length > 0 ? { pendingImages: images } : {}) };
      // Publish the removal and recovery information before unlinking any images.
      await this.#write(id, marker, true);
      const cleaned = await this.#finishPendingImages(id, marker).catch(() => false);
      return cleaned ? { changed: true } : { changed: true, attachmentCleanupPending: true };
    });
  }
}

export class MobileSessionPersistence extends SessionPersistence {
  constructor(context, { root, workspace = () => undefined, removeImages, rebaseWorkspace = snapshot => snapshot }) {
    super(context);
    const store = new MobileFileStore(root, workspace, removeImages, rebaseWorkspace);
    this.create = store.create.bind(store);
    this.open = store.open.bind(store);
    this.flush = store.flush.bind(store);
    this.stat = store.stat.bind(store);
    this.list = store.list.bind(store);
    this.export = store.export.bind(store);
    this.import = store.import.bind(store);
    this.listTrash = () => store.listWorkspaceTrashEntries(true);
    this.listTrashCandidates = () => store.listWorkspaceTrashEntries(false);
    this.moveSession = store.moveSession.bind(store);
    this.purgeSession = store.purgeSession.bind(store);
    this.finishPendingPurges = store.finishPendingPurges.bind(store);
    const failures = new Map();
    const eventBatches = new Map();
    const record = (sessionId, events) => {
      store.record(sessionId, events).catch(error => {
        if (!failures.has(sessionId)) failures.set(sessionId, error);
      });
    };
    context.on('session/event', (session, event) => {
      const batch = eventBatches.get(session.id);
      if (batch) batch.push(event);
      else record(session.id, [event]);
    });
    // Publish one compound synchronous operation as a single journal snapshot.
    this.batchEvents = (sessionId, operation) => {
      if (eventBatches.has(sessionId)) return operation();
      const batch = [];
      eventBatches.set(sessionId, batch);
      try {
        return operation();
      } finally {
        eventBatches.delete(sessionId);
        if (batch.length) record(sessionId, batch);
      }
    };
    this.checkpoint = async (sessionId) => {
      await store.checkpoint(sessionId);
      if (failures.has(sessionId)) throw failures.get(sessionId);
    };
    context.on('session/flush', session => this.checkpoint(session.id));
  }
}
