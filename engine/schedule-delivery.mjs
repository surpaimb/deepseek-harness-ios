import { createHash } from 'node:crypto';
import { createUserMessage, freezeMessage } from '@deepseek-ai/dsh-llm';

function timingIdentity(task) {
  const { title, prompt, ...timing } = task.record;
  return createHash('sha256').update(JSON.stringify([timing, task.target])).digest('hex');
}

function queuedMessage(agent, messageId) {
  return [...agent.inbox.nextTurn, ...agent.inbox.nextStep].find(message => message.id === messageId);
}

function receiptMatches(task, messageId, intent) {
  return task.lastDelivery?.messageId === messageId && task.target.sessionId === intent.targetSessionId;
}

async function persistedDelivery(persistence, sessionId, messageId) {
  await persistence.checkpoint(sessionId);
  const journal = await persistence.open(sessionId, 'read');
  try {
    const { events } = await journal.read(journal.inheritedEventCount);
    const recorded = events.find(event => (event.type === 'user/message' && event.data.id === messageId)
      || (event.type === 'agent/inbox/spliced' && event.data.inserted.some(message => message.id === messageId)));
    return recorded && new Date(recorded.time).toISOString();
  } finally {
    await journal.close();
  }
}

// Runs inside ScheduleRuntime's existing serialized transaction. The intent and
// the task receipts use its storage backend, while the message uses the session journal.
export class MobileScheduleDelivery {
  retries = new Map();

  constructor(intents) {
    this.intents = intents;
  }

  hasPending(task) {
    for (const [messageId, intent] of this.intents.entries()) {
      const member = intent.members.find(candidate => candidate.taskId === task.record.id);
      if (member && (receiptMatches(task, messageId, intent) || timingIdentity(task) === member.timingIdentity)) return true;
    }
    return false;
  }

  defer(messageId) {
    const delay = Math.min((this.retries.get(messageId)?.delay ?? 250) * 2, 30_000);
    this.retries.set(messageId, { delay, at: Date.now() + delay });
  }

  retryAt(runtime) {
    let next;
    for (const [messageId, retry] of this.retries) {
      const intent = this.intents.get(messageId);
      if (!intent || intent.members.some(member => runtime.executing.has(member.taskId))) continue;
      next = Math.min(next ?? retry.at, retry.at);
    }
    return next;
  }

  async deliver(runtime, target, deliveries, text, committed) {
    const message = createUserMessage({ content: [{ type: 'text', text }], source: { kind: 'schedule' } });
    const intent = {
      targetSessionId: target.sessionId,
      text,
      members: deliveries.map(({ task, occurrence }) => ({
        taskId: task.record.id, timingIdentity: timingIdentity(task), prompt: task.record.prompt,
        updatedAt: task.updatedAt, occurrence,
      })),
    };
    await this.intents.put(message.id, intent);
    try {
      await this.finish(runtime, intent, { agent: target.agent, messageId: message.id, remaining: deliveries, message, committed });
    } catch (error) {
      this.defer(message.id);
      throw error;
    }
  }

  async recover(runtime) {
    for (const [messageId, intent] of this.intents.entries()) {
      if (runtime.stopping) return;
      if (intent.members.some(member => runtime.executing.has(member.taskId))) continue;
      if ((this.retries.get(messageId)?.at ?? 0) > Date.now()) continue;
      try {
        await this.recoverIntent(runtime, messageId, intent);
        this.retries.delete(messageId);
      } catch (error) {
        this.defer(messageId);
        runtime.ctx.logger.warn(`schedule: could not reconcile pending reminder ${messageId}: ${String(error)}`);
      }
    }
  }

  async recoverIntent(runtime, messageId, intent) {
    const tasks = new Map(runtime.tasks().map(task => [task.record.id, task]));
    const remaining = [];
    const existingReceipts = [];
    for (const member of intent.members) {
      const task = tasks.get(member.taskId);
      if (task && receiptMatches(task, messageId, intent)) {
        existingReceipts.push(task);
      } else if (task?.status === 'active' && timingIdentity(task) === member.timingIdentity) {
        remaining.push({ task, occurrence: member.occurrence, edited: task.updatedAt !== member.updatedAt });
      }
    }
    if (remaining.length === 0 && existingReceipts.length === 0) {
      await this.intents.delete(messageId);
      return;
    }
    const deliveredAt = await persistedDelivery(runtime.ctx.sessionPersistence, intent.targetSessionId, messageId);
    if (deliveredAt === undefined) {
      if (existingReceipts.length > 0) throw new Error('A committed schedule receipt has no matching session input');
      // On a retry without an admitted message, use the current payload for edited tasks.
      if (remaining.length !== intent.members.length || remaining.some(entry => entry.edited)) {
        await this.intents.delete(messageId);
        return;
      }
    }
    const agent = await runtime.activate(intent.targetSessionId);
    if (runtime.stopping) return;
    await this.finish(runtime, intent, { agent, messageId, remaining, existingReceipts, deliveredAt });
  }

  async finish(runtime, intent, {
    agent, messageId, remaining, existingReceipts = [], deliveredAt, message,
    committed = new Set(existingReceipts.map(task => task.record.id)),
  }) {
    const held = [...remaining.map(({ task }) => task), ...existingReceipts]
      .filter(task => task.target.kind !== 'new').map(task => task.record.id);
    let execution;
    try {
      if (deliveredAt === undefined) {
        const input = message ?? freezeMessage({
          id: messageId, role: 'user', content: [{ type: 'text', text: intent.text }], source: { kind: 'schedule' },
        });
        ({ deliveredAt, execution } = await runtime.send(agent, intent.text, held, input));
      } else {
        const queued = queuedMessage(agent, messageId);
        if (queued && agent.status === 'idle') {
          // The locked mobile AgentLoop can wake its existing queue without
          // persisting a removal and reinsertion of the admitted message.
          agent.wakeDriver();
        }
        if (held.length > 0 && (queued || agent.status === 'running')) {
          for (const id of held) runtime.executing.add(id);
          execution = agent.whenIdle();
        }
      }
      const prompts = new Map(intent.members.map(member => [member.taskId, member.prompt]));
      for (const { task, occurrence } of remaining) {
        const receipt = { scheduledAt: occurrence.occurrenceAt, deliveredAt, messageId, targetSessionId: intent.targetSessionId };
        const advanced = runtime.advanced({ ...task, record: { ...task.record, prompt: prompts.get(task.record.id) } }, occurrence, receipt);
        await runtime.commit({ ...advanced, record: { ...advanced.record, prompt: task.record.prompt } });
        committed.add(task.record.id);
      }
    } finally {
      if (execution !== undefined) runtime.settle(held, committed, execution);
      else for (const id of held) runtime.executing.delete(id);
    }
    // An ended one-shot may still have its input queued. Keep its recovery pointer
    // until that input is consumed or removed, even when its receipt has committed.
    if (!queuedMessage(agent, messageId)) await this.intents.delete(messageId);
  }
}
