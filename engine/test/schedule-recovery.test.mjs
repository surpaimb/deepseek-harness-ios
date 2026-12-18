import assert from 'node:assert/strict';
import { test } from 'node:test';
import { MobileScheduleDelivery } from '../schedule-delivery.mjs';

const occurrenceAt = '2026-12-15T12:00:00.000Z';

function fixture(failure) {
  const intents = new Map();
  const persisted = [];
  const attempts = [];
  const receipts = [];
  const agent = { inbox: { nextTurn: [], nextStep: [] }, status: 'idle' };
  let task = {
    record: { id: 'scheduled-task', scheduledAt: occurrenceAt, prompt: 'Original prompt' },
    target: { kind: 'session', sessionId: 'original-session' }, status: 'active',
  };
  const runtime = {
    ctx: {
      logger: { warn() {} },
      sessionPersistence: {
        async checkpoint() {},
        async open() {
          return { inheritedEventCount: 0, async read() { return { events: persisted }; }, async close() {} };
        },
      },
    },
    executing: new Set(),
    tasks: () => [task],
    async activate() { return agent; },
    async send(_agent, _text, _held, message) {
      attempts.push(message.id);
      if (attempts.length === 1 && failure === 'session') throw new Error('Interrupted before input publication');
      persisted.push({ type: 'user/message', time: Date.parse(occurrenceAt), data: message });
      return { deliveredAt: occurrenceAt, execution: undefined };
    },
    advanced(original, _occurrence, receipt) {
      return { ...original, status: 'ended', lastDelivery: receipt, deliveredPrompt: original.record.prompt };
    },
    async commit(next) {
      if (failure === 'receipt') {
        failure = undefined;
        throw new Error('Interrupted before receipt publication');
      }
      task = next;
      receipts.push(next.lastDelivery);
    },
  };
  const journal = {
    entries: () => intents.entries(), get: id => intents.get(id),
    async put(id, value) { intents.set(id, structuredClone(value)); },
    async delete(id) { intents.delete(id); },
  };
  return { runtime, journal, intents, persisted, attempts, receipts, agent, task };
}

for (const failure of ['session', 'receipt']) {
  test(`timed delivery reconciles an interruption before ${failure} publication`, async () => {
    const { runtime, journal, intents, persisted, attempts, receipts, agent, task } = fixture(failure);
    const delivery = new MobileScheduleDelivery(journal);
    await assert.rejects(delivery.deliver(runtime, { sessionId: task.target.sessionId, agent },
      [{ task, occurrence: { occurrenceAt } }], task.record.prompt, new Set()), /Interrupted before/);
    const [messageId] = intents.keys();
    assert.equal(messageId, attempts[0]);
    assert.equal(delivery.hasPending(task), true);
    assert.ok(delivery.retryAt(runtime) > Date.now());
    assert.equal(persisted.length, failure === 'session' ? 0 : 1);

    // Reopen the same durable stores without any of the first process's memory.
    await new MobileScheduleDelivery(journal).recover(runtime);
    await new MobileScheduleDelivery(journal).recover(runtime);
    assert.deepEqual(attempts, failure === 'session' ? [messageId, messageId] : [messageId]);
    assert.deepEqual(persisted.map(event => event.data.id), [messageId]);
    assert.deepEqual(receipts.map(receipt => receipt.messageId), [messageId]);
    assert.equal(runtime.tasks()[0].status, 'ended');
    assert.equal(intents.size, 0);
  });
}
