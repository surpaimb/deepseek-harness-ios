import { lstat } from 'node:fs/promises';

const roomMessagePath = new URL('./DSBotRouting/room-message.mjs', import.meta.url);
const groupSearchPath = new URL('./DSBotRouting/group-search.js', import.meta.url);
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;
const validIDs = ids => Array.isArray(ids) && ids.every(id => typeof id === 'string' && uuid.test(id)) && new Set(ids).size === ids.length;

async function shipped(path) {
  try { return (await lstat(path)).isFile(); }
  catch (error) {
    if (error.code !== 'ENOENT') throw error;
    return false;
  }
}

export async function dispatchDSBotRouting(action, params, modulePath = roomMessagePath, searchPath = groupSearchPath) {
  if (action === 'search' || action === 'search/info') return searchGroup(action, params, searchPath);
  const available = await shipped(modulePath);
  if (action === 'info' && Object.keys(params).length === 0) return { available };
  if (action !== 'invite' || Object.keys(params).some(key => !['members', 'admin', 'mode', 'mentions', 'everyone'].includes(key))) {
    throw new Error('Choose an explicit DS Bot invite preview');
  }
  if (!available) throw new Error('The DS Bot routing module is not shipped');
  const { members, admin, mode, mentions, everyone } = params;
  if (!validIDs(members) || members.length < 2 || members.length > 12 ||
      (admin != null && !members.includes(admin)) || !['admin', 'everyone'].includes(mode) ||
      !validIDs(mentions) || mentions.length > members.length || !mentions.every(id => members.includes(id)) ||
      typeof everyone !== 'boolean' || (everyone && mentions.length > 0)) {
    throw new Error('Invalid DS Bot invite preview');
  }
  const { resolveUserInvite } = await import(modulePath);
  const route = resolveUserInvite({
    members: members.map(id => ({ id })), adminId: admin, mode,
    mentions: { all: everyone, found: mentions.map(id => ({ id })) },
  });
  return { members: route.to, ordered: route.ordered === true, reason: route.reason };
}

async function searchGroup(action, params, searchPath) {
  if (action === 'search/info' && Object.keys(params).length === 0) return { available: await shipped(searchPath) };
  const { texts, query, before } = params;
  if (action !== 'search' || Object.keys(params).some(key => !['texts', 'query', 'before'].includes(key)) ||
      !Array.isArray(texts) || texts.length > 128 || typeof query !== 'string' || query.trim() === '' || query.length > 200 ||
      (before !== undefined && (!Number.isInteger(before) || before < 1 || before > texts.length))) {
    throw new Error('Invalid DS Bot group search');
  }
  let size = 0;
  const records = texts.map((text, index) => {
    if (typeof text !== 'string') throw new Error('Invalid DS Bot group search');
    const bytes = Buffer.byteLength(text);
    size += bytes;
    if (bytes > 4096 || size > 32768) throw new Error('Invalid DS Bot group search');
    return { seq: index + 1, text };
  });
  if (!(await shipped(searchPath))) throw new Error('The DS Bot group search module is not shipped');
  const { searchGroupBook } = await import(searchPath);
  const { results, hasMore } = searchGroupBook(records, query, { before });
  return {
    hits: results.map(result => ({ seq: result.seq, before: result.before?.seq, after: result.after?.seq })),
    hasMore,
  };
}
