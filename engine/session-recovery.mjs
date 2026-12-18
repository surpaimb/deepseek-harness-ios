import { createUserMessage } from '@deepseek-ai/dsh-llm';

const continuation = 'Continue the interrupted work. Check the results of any operations that were in progress before repeating them.';

function inspect(events) {
  const boundary = events.findLast(event => event.type === 'turn/start' || event.type === 'turn/end');
  if (!boundary) return { available: false, reason: 'noInterruptedTurn' };
  if (boundary.type === 'turn/end') {
    const reason = boundary.data.reason;
    if (reason.kind !== 'interrupted' && !(reason.kind === 'aborted' && reason.reason?.kind === 'disposed')) {
      return { available: false, reason: 'noInterruptedTurn' };
    }
  }
  const continuationQueued = events.some(event => event.seq > boundary.seq && event.type === 'agent/inbox/spliced' &&
    event.data.inserted.some(message => message.source.kind === 'session-auto-resume'));
  if (continuationQueued) return { available: false, reason: 'continuationQueued' };
  return { available: true, turn: boundary.data.turn };
}

export function sessionRecovery(root, resume) {
  async function get(sessionId) {
    const agent = root.agents.get(sessionId);
    if (agent && agent.status !== 'idle') return { available: false, reason: 'sessionActive' };
    const store = root.sessionPersistence;
    await store.checkpoint(sessionId);
    const handle = await store.open(sessionId, 'read');
    try {
      if (handle.header.origin === 'subagent') return { available: false, reason: 'subagent' };
      return inspect((await handle.read()).events);
    } finally {
      await handle.close();
    }
  }

  async function submit(sessionId, turn) {
    if (!Number.isSafeInteger(turn) || turn < 1) throw new Error('Confirm the interrupted turn before continuing');
    const current = await get(sessionId);
    if (!current.available || current.turn !== turn) throw new Error('The interrupted turn is no longer available');
    if (!root.agents.get(sessionId)) await resume(sessionId);
    const agent = root.agents.get(sessionId);
    if (!agent) throw new Error('The session could not be restored');
    const cursor = agent.session.seq;
    const live = inspect(await agent.session.readEvents());
    if (root.agents.get(sessionId) !== agent || agent.status !== 'idle' || agent.session.seq !== cursor ||
        !live.available || live.turn !== turn || agent.inbox.nextTurn.length || agent.inbox.nextStep.length) {
      throw new Error('The session already has activity or queued input');
    }
    const request = createUserMessage({ source: { kind: 'session-auto-resume' }, content: [{ type: 'text', text: continuation }] });
    agent.followup(request);
    await root.sessionPersistence.checkpoint(sessionId);
    return { messageId: request.id };
  }

  return { get, submit };
}
