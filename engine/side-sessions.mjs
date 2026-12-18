import { randomUUID } from 'node:crypto';
import { buildForkSeed, buildSessionHeader } from '@deepseek-ai/dsh-session';
import { SessionPersistenceNotFoundError } from '@deepseek-ai/dsh-session-persistence';
import { validateSessionLog } from '@deepseek-ai/dsh-session-store';

function titleRecord(title) {
  if (typeof title !== 'string' || !title.trim() || Buffer.byteLength(title.trim()) > 256 || /[\u0000-\u001f\u007f]/u.test(title)) {
    throw new Error('Provide a single-line title up to 256 UTF-8 bytes');
  }
  return { title: title.trim(), source: { kind: 'user' }, messageSeqs: [] };
}

export async function createSideSession(root, workspace, { sessionId, throughSeq, title }) {
  if (!Number.isSafeInteger(throughSeq) || throughSeq < 0) throw new Error('Choose a conversation event to branch from');
  const data = titleRecord(title);
  const store = root.sessionPersistence;
  await store.checkpoint(sessionId);
  const parent = await store.open(sessionId, 'read');
  let seed;
  try {
    if (parent.header.origin === 'subagent' || parent.header.origin === 'side') throw new Error('Choose a main conversation');
    const { events } = await parent.read(0, throughSeq + 1);
    if (events.at(-1)?.seq !== throughSeq) throw new Error('The selected conversation event is missing');
    seed = buildForkSeed(events, throughSeq);
  } finally {
    await parent.close();
  }
  const header = buildSessionHeader(randomUUID(), { cwd: workspace, parentSession: sessionId, isSeeded: true, origin: 'side' });
  seed.push({ type: 'session/title', seq: seed.length, time: Math.max(Date.now(), seed.at(-1).time), data });
  const inheritedEventCount = throughSeq + 1;
  validateSessionLog(header, seed, inheritedEventCount, undefined, root.sessions.messageProjections);
  const child = await store.create(header, { inheritedEventCount, parentSource: { sessionId, endSeq: inheritedEventCount, events: seed } });
  await child.close();
  return { sessionId: header.id, parentSessionId: sessionId, inheritedEventCount, title: data.title };
}

export async function renameSideSession(root, sessionId, title) {
  const data = titleRecord(title);
  const store = root.sessionPersistence;
  const live = root.sessions.get(sessionId);
  if (live) {
    if (live.header.origin !== 'side') throw new SessionPersistenceNotFoundError(sessionId);
    live.append('session/title', data);
    await store.checkpoint(sessionId);
  } else {
    const handle = await store.open(sessionId, 'write');
    try {
      if (handle.header.origin !== 'side') throw new SessionPersistenceNotFoundError(sessionId);
      const { events } = await handle.read();
      await handle.append([{ type: 'session/title', seq: events.length, time: Math.max(Date.now(), events.at(-1).time), data }]);
    } finally {
      await handle.close();
    }
  }
  return {};
}
