import { createHash } from 'node:crypto';
import { crc32 } from 'node:zlib';
import { AttachmentError } from '@deepseek-ai/dsh-attachment';
import { createAssistantMessage, createSystemMessage, createUserMessage } from '@deepseek-ai/dsh-llm';
import { SESSION_FORMAT_VERSION } from '@deepseek-ai/dsh-session';
import { validateSessionLog } from '@deepseek-ai/dsh-session-store';
import { materializeCreateHeader, SessionAlreadyExistsError, validateStoredEvents } from '@deepseek-ai/dsh-session-persistence';
import yauzl from 'yauzl';

const maxSourceBytes = 10 * 1024 * 1024;
const maxEntryBytes = 4 * 1024 * 1024;
const maxExpandedBytes = 12 * 1024 * 1024;
const maxConversations = 1000;
const maxMessages = 20_000;
const maxSelectedBranches = 32;
const maxZipEntries = 16_384;
const maxArchiveImages = 24;
const maxArchiveImageBytes = 8 * 1024 * 1024;
const exportSource = 'deepseek-chat-export';
const conversationIdPattern = /^[a-zA-Z0-9_-]{1,128}$/;
const decoder = new TextDecoder('utf-8', { fatal: true });
const activeImports = new WeakSet();

class ExportError extends Error {}

function decodeSource(encoded) {
  if (typeof encoded !== 'string' || !encoded.length) throw new ExportError('Provide a DeepSeek history export');
  if (encoded.length > Math.ceil(maxSourceBytes / 3) * 4) {
    throw new ExportError('The DeepSeek history export exceeds 10 MiB');
  }
  const data = Buffer.from(encoded, 'base64');
  if (data.length > maxSourceBytes) throw new ExportError('The DeepSeek history export exceeds 10 MiB');
  if (data.toString('base64') !== encoded) throw new ExportError('Invalid DeepSeek history export encoding');
  return data;
}

function parseJSON(data) {
  try {
    return JSON.parse(decoder.decode(data));
  } catch {
    throw new ExportError('Invalid UTF-8 JSON in the DeepSeek history export');
  }
}

function validateCount(conversations) {
  if (!Array.isArray(conversations) || conversations.length === 0) {
    throw new ExportError('The DeepSeek export contains no conversation list');
  }
  if (conversations.length > maxConversations) throw new ExportError('Import at most 1000 conversations at a time');
  return conversations;
}

function requireConversationId(id) {
  if (typeof id !== 'string' || !conversationIdPattern.test(id)) {
    throw new ExportError('Invalid DeepSeek conversation identity');
  }
  return id;
}

async function readZip(data, attachments, branches) {
  let zip;
  try {
    zip = await yauzl.fromBufferPromise(data, { strictFileNames: true, validateEntrySizes: true });
    if (zip.entryCount > maxZipEntries) throw new ExportError('The DeepSeek export contains too many ZIP entries');
    const entries = new Map();
    for await (const entry of zip.eachEntry()) {
      if (entries.has(entry.fileName)) throw new ExportError('Duplicate path in the DeepSeek export ZIP');
      entries.set(entry.fileName, entry);
    }
    let expandedBytes = 0;
    async function readEntry(entry) {
      const chunks = [];
      for await (const chunk of await zip.openReadStreamPromise(entry)) chunks.push(chunk);
      const bytes = Buffer.concat(chunks);
      if (crc32(bytes) !== entry.crc32) throw new ExportError('Damaged entry in the DeepSeek export ZIP');
      return bytes;
    }
    async function readJSON(name) {
      const entry = entries.get(name);
      if (!entry) throw new ExportError('A required DeepSeek export ZIP entry is missing');
      if (((entry.externalFileAttributes >>> 16) & 0xf000) === 0xa000) {
        throw new ExportError('A required DeepSeek export ZIP entry is a symbolic link');
      }
      if (entry.uncompressedSize > maxEntryBytes || expandedBytes + entry.uncompressedSize > maxExpandedBytes) {
        throw new ExportError('DeepSeek ZIP conversation data exceeds 4 MiB per entry or 12 MiB total');
      }
      expandedBytes += entry.uncompressedSize;
      return parseJSON(await readEntry(entry));
    }
    if (!entries.has('manifest.json') && entries.has('conversations.json')) {
      if (branches) throw new ExportError('Branch selection requires a DeepSeek v3 ZIP');
      return { format: 'legacy', plans: prepareConversations(validateCount(await readJSON('conversations.json')), true) };
    }
    if ((await readJSON('manifest.json'))?.export_format_version !== 3) {
      throw new ExportError('Unsupported DeepSeek export ZIP version');
    }
    const index = validateCount(await readJSON('chat_session_index.json'));
    const ids = new Set();
    const conversations = [];
    for (const row of index) {
      const id = requireConversationId(row?.id);
      if (ids.has(id)) throw new ExportError('Duplicate conversation identity in the DeepSeek export index');
      ids.add(id);
      const conversation = await readJSON(`chat_sessions/${id}.json`);
      if (conversation?.id !== id) throw new ExportError('DeepSeek conversation does not match its export index');
      conversations.push(conversation);
    }
    if (branches?.preview) return previewBranches(conversations);
    const plans = branches ? prepareAlternateBranches(conversations, branches.selections) : prepareConversations(conversations, false);
    if (attachments) {
      let attempted = 0;
      let bytesRead = 0;
      await prepareImages(plans, attachments, async name => {
        const entry = entries.get(name);
        if (!entry || entry.uncompressedSize < 1 || entry.uncompressedSize > attachments.imageLimits.maxImageBytes ||
            attempted === maxArchiveImages || bytesRead + entry.uncompressedSize > maxArchiveImageBytes) return;
        const type = (entry.externalFileAttributes >>> 16) & 0xf000;
        if (type !== 0 && type !== 0x8000) return;
        attempted += 1;
        bytesRead += entry.uncompressedSize;
        try {
          return await readEntry(entry);
        } catch {
          // An optional image that cannot be read keeps its file reference.
        }
      });
    }
    return { format: 'v3', plans };
  } catch (error) {
    if (error instanceof ExportError) throw error;
    throw new ExportError('Invalid or damaged DeepSeek export ZIP');
  } finally {
    zip?.close();
  }
}

function validTime(value, fallback) {
  if (value == null && fallback !== undefined) return fallback;
  const time = typeof value === 'string' ? Date.parse(value) : NaN;
  if (!Number.isSafeInteger(time) || time < 0) throw new ExportError('Invalid DeepSeek message timestamp');
  return time;
}

function requireNodeId(id, legacy) {
  const valid = legacy ? typeof id === 'string' && id.length > 0 && id.length <= 128
    : Number.isSafeInteger(id) && id >= 0;
  if (!valid) throw new ExportError('Invalid DeepSeek message identity');
  return id;
}

function collectNodes(conversation, legacy, createdAt) {
  const mapping = conversation.mapping;
  const entries = legacy
    ? mapping && typeof mapping === 'object' && !Array.isArray(mapping) && Object.entries(mapping)
    : conversation.messages;
  if (!Array.isArray(entries) || entries.length === 0 || entries.length > maxMessages) {
    throw new ExportError('Expected 1 to 20000 DeepSeek message nodes in each conversation');
  }
  const nodes = new Map();
  for (const entry of entries) {
    const [rawId, node] = legacy ? entry : [entry?.id, entry];
    const id = requireNodeId(rawId, legacy);
    if (!node || node.id !== id || nodes.has(id)) throw new ExportError('Invalid or duplicate DeepSeek message node');
    const parent = legacy ? node.parent : node.parent_id;
    const message = legacy ? node.message : node;
    if (message !== null && (!Array.isArray(message?.fragments) || message.fragments.length > maxMessages ||
        (!legacy && message.role !== 'USER' && message.role !== 'ASSISTANT'))) {
      throw new ExportError('Invalid DeepSeek message fragments or role');
    }
    nodes.set(id, {
      id, parent: parent === null ? null : requireNodeId(parent, legacy), message,
      time: validTime(message?.inserted_at, createdAt),
    });
  }
  return nodes;
}

function branchLeaves(nodes) {
  const ancestors = new Set();
  for (const { parent } of nodes.values()) {
    if (parent === null) continue;
    if (!nodes.has(parent)) throw new ExportError('DeepSeek message parent is missing');
    ancestors.add(parent);
  }
  const checked = new Set();
  for (const { id } of nodes.values()) {
    const path = new Set();
    for (let current = id; current !== null && !checked.has(current); current = nodes.get(current).parent) {
      if (path.has(current)) throw new ExportError('DeepSeek message tree contains a cycle');
      path.add(current);
    }
    for (const current of path) checked.add(current);
  }

  return [...nodes.values()].filter(({ id, message }) => !ancestors.has(id) && message !== null);
}

function currentBranchEnd(nodes, leaves, selected, legacy) {
  const end = nodes.get(selected) ?? leaves.toSorted((a, b) => legacy
    ? b.time - a.time || b.id.localeCompare(a.id, 'en', { numeric: true }) : b.id - a.id)[0];
  if (!end) throw new ExportError('DeepSeek conversation has no message branch');
  return end;
}

function branchPath(nodes, end) {
  const branch = [];
  for (let node = end; node; node = nodes.get(node.parent)) {
    if (node.message !== null) branch.push(node);
  }
  return branch.reverse();
}

function normalizedText(value, maxBytes) {
  if (typeof value !== 'string') return '';
  let bytes = 0;
  let result = '';
  for (const symbol of value.trim().replace(/\s+/gu, ' ')) {
    bytes += Buffer.byteLength(symbol);
    if (bytes > maxBytes) break;
    result += symbol;
  }
  return result;
}

function asFileBlock(file) {
  if (typeof file?.file_name !== 'string') throw new ExportError('Invalid DeepSeek attachment name');
  const name = normalizedText(file.file_name.replace(/[\\/\x00-\x1f\x7f]/g, '_'), 180) || 'attachment';
  const bytes = file.file_size ?? 0;
  if (!Number.isSafeInteger(bytes) || bytes < 0) throw new ExportError('Invalid DeepSeek attachment size');
  // The fallback describes the archive entry without exposing its path or bytes.
  const sourceId = typeof file.id === 'string' ? file.id.slice(0, 128) : null;
  const digest = createHash('sha256').update(JSON.stringify(['deepseek-history-reference', sourceId, name, bytes])).digest('hex');
  return { type: 'file', attachment: { attachmentId: `sha256:${digest}`, name, bytes } };
}

function imagePath(file, sourceId) {
  const path = file.export_path;
  const prefix = `chat_sessions/${sourceId}_files/`;
  if (file.is_image !== true || typeof path !== 'string' || Buffer.byteLength(path) > 768 || !path.startsWith(prefix)) return;
  const name = path.slice(prefix.length);
  if (name && name !== '.' && name !== '..' && !/[/\\\x00-\x1f\x7f]/u.test(name)) return path;
}

function collectTurns(branch, legacy, sourceId) {
  const turns = [];
  let fileReferences = 0;
  let omittedFragments = 0;
  for (const { message, time } of branch) {
    const user = [];
    const assistant = [];
    const imageCandidates = [];
    const isUser = legacy || message.role === 'USER';
    const isAssistant = legacy || message.role === 'ASSISTANT';
    const replyAvailable = (message.status == null || message.status === 'FINISHED') &&
      !message.fragments.some(fragment => fragment?.type === 'TEMPLATE_RESPONSE');
    for (const fragment of message.fragments) {
      if (typeof fragment?.type !== 'string') throw new ExportError('Invalid DeepSeek history fragment');
      const { type, content } = fragment;
      if (isUser && type === 'FILE') {
        if (!Array.isArray(fragment.files)) throw new ExportError('Invalid DeepSeek attachment list');
        for (const file of fragment.files) {
          const index = user.push(asFileBlock(file)) - 1;
          const path = !legacy && imagePath(file, sourceId);
          if (path) imageCandidates.push({ index, path });
        }
        fileReferences += fragment.files.length;
      } else if ((isUser && type === 'REQUEST') || (isAssistant && (type === 'RESPONSE' || type === 'THINK'))) {
        if (typeof content !== 'string') throw new ExportError('Invalid DeepSeek message text');
        if (type === 'REQUEST') user.push({ type: 'text', text: content });
        else if (replyAvailable && content) assistant.push({ type: type === 'THINK' ? 'reasoning' : 'text', text: content });
        else if (!replyAvailable) omittedFragments += 1;
      } else {
        omittedFragments += 1;
      }
    }
    if (user.length) turns.push({ time, user, imageCandidates, assistant: [], replyTime: time });
    if (assistant.length) {
      const last = turns.at(-1);
      if (!last) throw new ExportError('DeepSeek conversation starts with an assistant reply');
      for (const block of assistant) last.assistant.push(block);
      last.replyTime = time;
    }
  }
  if (!turns.length) throw new ExportError('DeepSeek conversation has no importable user message');
  return { turns, fileReferences, omittedFragments };
}

function prepareConversation(conversation, legacy) {
  const sourceId = requireConversationId(conversation?.id);
  const createdAt = validTime(conversation.inserted_at);
  const nodes = collectNodes(conversation, legacy, createdAt);
  const selected = legacy ? conversation.current_node ?? conversation.current_message_id : conversation.current_message_id;
  const end = currentBranchEnd(nodes, branchLeaves(nodes), legacy && typeof selected === 'number' ? String(selected) : selected, legacy);
  const branch = branchPath(nodes, end);
  const projection = collectTurns(branch, legacy, sourceId);
  const title = normalizedText(conversation.title, 80);
  return { sourceId, createdAt, title, images: new Map(), storedImages: 0, ...projection };
}

function validateBranchSelections(selections) {
  if (!Array.isArray(selections) || selections.length < 1 || selections.length > maxSelectedBranches) {
    throw new ExportError(`Choose 1 to ${maxSelectedBranches} alternate DeepSeek branches`);
  }
  const unique = new Set();
  return selections.map(selection => {
    if (!selection || typeof selection !== 'object' || Array.isArray(selection) || Object.keys(selection).length !== 2) {
      throw new ExportError('Invalid DeepSeek branch selection');
    }
    const conversationId = requireConversationId(selection.conversationId);
    const endMessageId = requireNodeId(selection.endMessageId, false);
    const key = `${conversationId}:${endMessageId}`;
    if (unique.has(key)) throw new ExportError('Duplicate DeepSeek branch selection');
    unique.add(key);
    return { conversationId, endMessageId };
  });
}

function alternateBranchTrees(conversations) {
  let messages = 0;
  return new Map(conversations.map(conversation => {
    const sourceId = requireConversationId(conversation.id);
    const title = normalizedText(conversation.title, 80);
    const createdAt = validTime(conversation.inserted_at);
    const nodes = collectNodes(conversation, false, createdAt);
    messages += nodes.size;
    if (messages > maxMessages) throw new ExportError('Import at most 20000 DeepSeek message nodes at a time');
    const leaves = branchLeaves(nodes);
    for (const { id, parent, message } of nodes.values()) {
      if (parent === null ? message.role !== 'USER' : parent >= id || nodes.get(parent).message.role === message.role) {
        throw new ExportError('Invalid DeepSeek v3 branch parent order or role');
      }
    }
    const current = currentBranchEnd(nodes, leaves, conversation.current_message_id, false);
    const alternates = new Map(leaves.filter(leaf => leaf.id !== current.id)
      .sort((a, b) => a.id - b.id).map(leaf => [leaf.id, leaf]));
    return [sourceId, { title, createdAt, nodes, currentMessageId: current.id, alternates }];
  }));
}

function previewBranches(conversations) {
  return [...alternateBranchTrees(conversations)].map(([conversationId, item]) => ({
    conversationId, title: item.title, currentMessageId: item.currentMessageId,
    branches: [...item.alternates.values()].map(({ id, message, time }) => {
      const type = message.role === 'USER' ? 'REQUEST' : 'RESPONSE';
      const visible = message.role === 'USER' || ((message.status == null || message.status === 'FINISHED') &&
        !message.fragments.some(fragment => fragment?.type === 'TEMPLATE_RESPONSE'));
      const text = visible ? message.fragments.find(fragment => fragment?.type === type && typeof fragment.content === 'string')?.content : '';
      return { endMessageId: id, updatedAt: time, excerpt: normalizedText(text, 120) };
    }),
  }));
}

function prepareAlternateBranches(conversations, selections) {
  const trees = alternateBranchTrees(conversations);
  let expandedNodes = 0;
  let expandedBytes = 0;
  return selections.map(selection => {
    const { conversationId, endMessageId } = selection;
    const tree = trees.get(conversationId);
    const end = tree?.alternates.get(endMessageId);
    if (!end) throw new ExportError('The selected DeepSeek branch is not an alternate leaf in this export');
    const path = branchPath(tree.nodes, end);
    expandedNodes += path.length;
    if (expandedNodes > maxMessages) throw new ExportError('Selected DeepSeek branches exceed 20000 expanded message nodes');
    const projection = collectTurns(path, false, conversationId);
    expandedBytes += Buffer.byteLength(JSON.stringify(projection.turns));
    if (expandedBytes > maxExpandedBytes) throw new ExportError('Selected DeepSeek branches exceed 12 MiB of expanded content');
    const digest = createHash('sha256').update(JSON.stringify([conversationId, path.map(node => node.id)])).digest('hex');
    const suffix = ` · #${endMessageId}`;
    const title = normalizedText(tree.title || 'DeepSeek', 80 - Buffer.byteLength(suffix)) + suffix;
    return { id: `deepseek-branch-${digest}`, branch: selection, title, createdAt: tree.createdAt,
      images: new Map(), storedImages: 0, ...projection };
  });
}

async function prepareImages(plans, attachments, readImage) {
  const objects = new Map();
  const normalized = new Map();
  let normalizedBytes = 0;
  const { maxImagesPerMessage, maxMessageImageBytes } = attachments.imageLimits;
  for (const plan of plans) {
    for (const turn of plan.turns) {
      let count = 0;
      let bytes = 0;
      for (const { index, path } of turn.imageCandidates) {
        if (count === maxImagesPerMessage) break;
        if (!objects.has(path)) {
          const data = await readImage(path);
          const mediaType = data?.subarray(0, 8).toString('hex') === '89504e470d0a1a0a' ? 'image/png'
            : data?.[0] === 0xff && data[1] === 0xd8 && data[2] === 0xff ? 'image/jpeg' : undefined;
          let prepared;
          if (mediaType) {
            try {
              prepared = attachments.prepare({ data, mediaType });
              const existing = normalized.get(prepared.ref.attachmentId);
              if (existing) prepared = existing;
              else if (normalizedBytes + prepared.ref.bytes <= maxArchiveImageBytes) {
                normalized.set(prepared.ref.attachmentId, prepared);
                normalizedBytes += prepared.ref.bytes;
              } else prepared = undefined;
            } catch (error) {
              if (!(error instanceof AttachmentError)) throw error;
            }
          }
          objects.set(path, prepared);
        }
        const image = objects.get(path);
        if (!image || bytes + image.ref.bytes > maxMessageImageBytes) continue;
        const { name } = turn.user[index].attachment;
        turn.user[index] = { type: 'image', attachment: { ...image.ref, name } };
        plan.images.set(image.ref.attachmentId, image);
        plan.storedImages += 1;
        count += 1;
        bytes += image.ref.bytes;
      }
    }
  }
}

function buildJournal({ sourceId, id = `deepseek-${createHash('sha256').update(sourceId).digest('hex')}`,
  branch, title, createdAt, turns, fileReferences, storedImages, omittedFragments }, cwd) {
  const header = materializeCreateHeader({ version: SESSION_FORMAT_VERSION, id, createdAt, cwd, isSeeded: false });
  const events = [];
  let time = createdAt;
  const append = (type, at, data, surfaceOp) => {
    time = Math.max(time, at);
    events.push({ type, seq: events.length, time, data, ...(surfaceOp ? { surfaceOp } : {}) });
  };
  for (const [index, item] of turns.entries()) {
    const turn = index + 1;
    const step = 1;
    append('turn/start', item.time, { turn });
    append('step/start', item.time, { turn, step });
    if (index === 0) {
      append('system/message', item.time, { turn, step, message: createSystemMessage('') }, 'append');
    }
    append('user/message', item.time, createUserMessage({ content: item.user, source: { kind: 'user' } }), 'append');
    if (item.assistant.length) {
      const message = createAssistantMessage({ content: item.assistant, source: { provider: exportSource, model: exportSource } });
      append('assistant/message', item.replyTime, { turn, step, message, stream: [] }, 'append');
    }
    const reason = item.assistant.length ? { kind: 'completed' } : {
      kind: 'error', error: { code: 'DEEPSEEK_EXPORT_NO_REPLY', message: 'The export has no complete assistant reply for this turn.' },
    };
    append('step/end', item.replyTime, { turn, step });
    append('turn/end', item.replyTime, { turn, reason });
  }
  if (title) append('session/title', time, { title, messageSeqs: [], source: { kind: 'user' } });
  const value = { header, events: validateStoredEvents(header, events), inheritedEventCount: 0 };
  validateSessionLog(header, value.events, value.inheritedEventCount);
  return { value, summary: { sessionId: id, title, fileReferences, storedImages, omittedFragments, ...(branch ? { branch } : {}) } };
}

function prepareConversations(conversations, legacy) {
  const plans = [];
  const ids = new Set();
  let messages = 0;
  for (const conversation of conversations) {
    const id = requireConversationId(conversation?.id);
    if (ids.has(id)) throw new ExportError('Duplicate DeepSeek conversation identity');
    ids.add(id);
    if (legacy && typeof conversation.mapping === 'object' && conversation.mapping !== null) {
      messages += Object.keys(conversation.mapping).length;
    } else if (!legacy && Array.isArray(conversation.messages)) {
      messages += conversation.messages.length;
    }
    if (messages > maxMessages) throw new ExportError('Import at most 20000 DeepSeek message nodes at a time');
    plans.push(prepareConversation(conversation, legacy));
  }
  return plans;
}

async function importExport(encoded, cwd, persistence, attachments, branches) {
  const data = decodeSource(encoded);
  const isZip = data[0] === 0x50 && data[1] === 0x4b;
  if (branches) {
    if (!isZip) throw new ExportError('Branch selection requires a DeepSeek v3 ZIP');
    if (createHash('sha256').update(data).digest('hex') !== branches.sourceDigest) {
      throw new ExportError('The DeepSeek export changed after branch preview');
    }
    branches = { selections: validateBranchSelections(branches.selections) };
  }
  const { format, plans } = isZip ? await readZip(data, attachments, branches)
    : { format: 'legacy', plans: prepareConversations(validateCount(parseJSON(data)), true) };
  const contents = plans.map(plan => ({ ...buildJournal(plan, cwd), images: plan.images }));
  const sessions = [];
  for (const { value, summary, images } of contents) {
    let status = 'alreadyImported';
    if (!await persistence.stat(summary.sessionId)) {
      try {
        await persistence.import(value, async () => {
          for (const image of images.values()) await attachments.publish(image);
        });
        status = 'imported';
      } catch (error) {
        if (!(error instanceof SessionAlreadyExistsError)) throw error;
      }
    }
    sessions.push({ ...summary, status, storedImages: status === 'imported' ? summary.storedImages : 0 });
  }
  return { format, sessions };
}

export async function previewDeepSeekHistoryBranches(encoded) {
  const data = decodeSource(encoded);
  if (data[0] !== 0x50 || data[1] !== 0x4b) throw new ExportError('Branch selection requires a DeepSeek v3 ZIP');
  const conversations = await readZip(data, undefined, { preview: true });
  return { sourceDigest: createHash('sha256').update(data).digest('hex'), conversations };
}

export async function importDeepSeekHistory(encoded, cwd, persistence, attachments, branches) {
  if (activeImports.has(persistence)) throw new ExportError('A DeepSeek history import is already running');
  activeImports.add(persistence);
  try {
    return await importExport(encoded, cwd, persistence, attachments, branches);
  } finally {
    activeImports.delete(persistence);
  }
}
