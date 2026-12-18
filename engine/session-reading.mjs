import { SessionPersistenceNotFoundError } from '@deepseek-ai/dsh-session-persistence';

function status(sessionId, completedTurn = 0) {
  return { sessionId, completedTurn, readTurn: completedTurn, manualUnread: false, failed: false };
}

export function observeSessionReading(root, notify) {
  const records = new Map();

  function publish(state) {
    records.set(state.sessionId, state);
    notify('session.reading-changed', state);
  }

  root.on('session/event', (session, event) => {
    if (event.type !== 'turn/end' || session.header.origin === 'subagent') return;
    const { id } = session;
    const { turn, reason } = event.data;
    const previous = records.get(id) ?? status(id, Math.max(0, turn - 1));
    publish({ ...previous, completedTurn: turn, failed: reason.kind === 'error' });
  });

  async function get(sessionId) {
    const store = root.sessionPersistence;
    await store.checkpoint(sessionId);
    const log = await store.open(sessionId, 'read');
    let lastCompleted = 0;
    try {
      if (log.header.origin === 'subagent') throw new SessionPersistenceNotFoundError(sessionId);
      if (!records.has(sessionId)) {
        const { events } = await log.read();
        lastCompleted = events.findLast(event => event.type === 'turn/end')?.data.turn ?? 0;
      }
    } finally {
      await log.close();
    }
    const value = records.get(sessionId) ?? status(sessionId, lastCompleted);
    records.set(sessionId, value);
    return value;
  }

  return {
    get,
    forget(sessionId) { records.delete(sessionId); },
    async mark(sessionId, action, throughTurn) {
      if (action === 'unread' ? throughTurn !== undefined
          : (action !== 'read' && action !== 'acknowledge') || !Number.isSafeInteger(throughTurn) || throughTurn < 0) {
        throw new Error('Choose unread, read through a completed turn, or acknowledge a completed turn');
      }
      const initial = await get(sessionId);
      const current = records.get(sessionId) ?? initial;
      const changed = action === 'unread' ? { ...current, manualUnread: true } : {
        ...current,
        readTurn: Math.max(current.readTurn, Math.min(throughTurn, current.completedTurn)),
        manualUnread: action === 'read' ? false : current.manualUnread,
      };
      if (changed.readTurn !== current.readTurn || changed.manualUnread !== current.manualUnread) publish(changed);
      return {};
    },
  };
}
