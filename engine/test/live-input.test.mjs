import assert from 'node:assert/strict';
import { mkdtemp, realpath, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import { createUserMessage } from '@deepseek-ai/dsh-llm';
import { SESSION_FORMAT_VERSION } from '@deepseek-ai/dsh-session';
import { MobileSessionPersistence } from '../persistence.mjs';

test('persists the two inbox splices of a queued-message move in one journal append', async t => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'dsh-input-journal-')));
  const ctx = new Context();
  let handle;
  t.after(async () => {
    try {
      await handle?.close();
      await ctx.fiber.dispose();
    }
    finally { await rm(root, { recursive: true, force: true }); }
  });
  await ctx.plugin(MobileSessionPersistence, { root });
  const session = { id: 'local-input-fixture' };
  handle = await ctx.sessionPersistence.create({
    ...session, version: SESSION_FORMAT_VERSION, createdAt: Date.now(), origin: 'main',
  });
  const appends = [];
  const write = handle.append;
  handle.append = (events, options) => {
    appends.push(events);
    return write(events, options);
  };
  const message = createUserMessage({ source: { kind: 'user' }, content: [{ type: 'text', text: 'Queue fixture' }] });
  function emitSplice(seq, target, inserted, removal = {}) {
    ctx.emit('session/event', session, {
      seq, type: 'agent/inbox/spliced', time: Date.now(), data: { target, start: 0, inserted, ...removal },
    });
  }

  emitSplice(0, 'next-turn', [message]);
  await ctx.sessionPersistence.checkpoint(session.id);
  ctx.sessionPersistence.batchEvents(session.id, () => {
    emitSplice(1, 'next-turn', [], { removedCount: 1, outcome: 'canceled' });
    emitSplice(2, 'next-step', [message]);
  });
  await ctx.sessionPersistence.checkpoint(session.id);

  assert.deepEqual(appends.map(batch => batch.map(event => event.seq)), [[0], [1, 2]]);
  const persisted = await ctx.sessionPersistence.open(session.id, 'read');
  try {
    assert.deepEqual((await persisted.read()).events, appends.flat());
  } finally {
    await persisted.close();
  }
});
