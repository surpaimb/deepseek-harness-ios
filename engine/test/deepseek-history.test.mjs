import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdtemp, mkdir, readdir, realpath, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { crc32, deflateRawSync } from 'node:zlib';
import jpeg from 'jpeg-js';
import { PNG } from 'pngjs';
import { startFixture } from '../../Examples/VerificationApp/mock-model.mjs';
import { importDeepSeekHistory } from '../deepseek-history.mjs';
import { createRuntime } from '../runtime.mjs';
import { MobileTransport } from '../transport.mjs';

const creationTime = '2026-10-12T08:51:03.050Z';
const questionTime = '2026-10-12T08:51:04.125Z';
const answerTime = '2026-10-12T08:51:04.118Z';
const historicQuestion = 'Remember the park name for next time.';
const historicAnswer = 'The park name is Green Pine.';
const historicThought = 'The user asked me to remember a name.';

function v3Conversation(id = 'sample-selected-branch') {
  return {
    id, title: '  Park   notes  ', inserted_at: creationTime, current_message_id: 2,
    account_api_key: 'ignored-account-metadata',
    messages: [
      { id: 9, parent_id: 1, role: 'ASSISTANT', status: 'FINISHED', inserted_at: answerTime,
        fragments: [{ type: 'RESPONSE', content: 'Unselected answer.' }] },
      { id: 1, parent_id: null, role: 'USER', status: 'FINISHED', inserted_at: questionTime, fragments: [
        { type: 'REQUEST', content: historicQuestion },
        { type: 'FILE', files: [{ id: 'file-1', file_name: 'park.png', file_size: 12,
          is_image: true, export_path: 'chat_sessions/sample-selected-branch_files/park.png' }] },
      ] },
      { id: 2, parent_id: 1, role: 'ASSISTANT', status: 'FINISHED', inserted_at: answerTime, fragments: [
        { type: 'THINK', content: historicThought },
        { type: 'TOOL_SEARCH', results: [] },
        { type: 'RESPONSE', content: historicAnswer },
      ] },
    ],
  };
}

function legacyConversation(id = 'legacy-park') {
  return {
    id, title: '旧版记录', inserted_at: creationTime,
    mapping: {
      root: { id: 'root', parent: null, message: null },
      '1': { id: '1', parent: 'root', message: { inserted_at: questionTime, fragments: [
        { type: 'REQUEST', content: historicQuestion },
        { type: 'THINK', content: historicThought },
        { type: 'RESPONSE', content: historicAnswer },
      ] } },
    },
  };
}

function v3Entries(conversations = [v3Conversation()]) {
  return {
    'manifest.json': JSON.stringify({ export_format_version: 3 }),
    'chat_session_index.json': JSON.stringify(conversations.map(({ id }) => ({ id }))),
    ...Object.fromEntries(conversations.map(conversation => [`chat_sessions/${conversation.id}.json`, JSON.stringify(conversation)])),
    'chat_sessions/sample-selected-branch_files/park.png': 'synthetic image export entry',
  };
}

// Build small deterministic ZIP fixtures using only the Node standard library.
function zip(entries, { descriptors = false, corrupt = new Set(), symlinks = new Set() } = {}) {
  const local = [];
  const central = [];
  let offset = 0;
  for (const [path, text] of Object.entries(entries)) {
    const name = Buffer.from(path);
    const data = Buffer.from(text);
    const compressed = deflateRawSync(data);
    const checksum = crc32(data);
    const header = Buffer.alloc(30);
    header.writeUInt32LE(0x04034b50);
    header.writeUInt16LE(20, 4);
    header.writeUInt16LE(0x800 | (descriptors ? 8 : 0), 6);
    header.writeUInt16LE(8, 8);
    if (!descriptors) {
      header.writeUInt32LE(checksum, 14);
      header.writeUInt32LE(compressed.length, 18);
      header.writeUInt32LE(data.length, 22);
    }
    header.writeUInt16LE(name.length, 26);
    local.push(header, name, compressed);
    const entry = Buffer.alloc(46);
    entry.writeUInt32LE(0x02014b50);
    entry.writeUInt16LE(0x314, 4);
    header.copy(entry, 6, 4, 30);
    entry.writeUInt32LE(corrupt.has(path) ? (checksum ^ 1) >>> 0 : checksum, 16);
    entry.writeUInt32LE(compressed.length, 20);
    entry.writeUInt32LE(data.length, 24);
    if (symlinks.has(path)) entry.writeUInt32LE(0xa0000000, 38);
    entry.writeUInt32LE(offset, 42);
    central.push(entry, name);
    offset += header.length + name.length + compressed.length;
    if (descriptors) {
      const descriptor = Buffer.alloc(16);
      descriptor.writeUInt32LE(0x08074b50);
      descriptor.writeUInt32LE(checksum, 4);
      descriptor.writeUInt32LE(compressed.length, 8);
      descriptor.writeUInt32LE(data.length, 12);
      local.push(descriptor);
      offset += descriptor.length;
    }
  }
  const directory = Buffer.concat(central);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50);
  end.writeUInt16LE(Object.keys(entries).length, 8);
  end.writeUInt16LE(Object.keys(entries).length, 10);
  end.writeUInt32LE(directory.length, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...local, directory, end]);
}

async function openRuntime(t) {
  const folder = await realpath(await mkdtemp(join(tmpdir(), 'dsh-deepseek-import-')));
  t.after(() => rm(folder, { recursive: true, force: true }));
  const cwd = join(folder, 'workspace');
  await mkdir(cwd);
  const model = startFixture(0);
  t.after(() => { model.closeAllConnections(); model.close(); });
  await once(model, 'listening');
  const calls = [];
  model.on('request', request => {
    const parts = [];
    request.on('data', data => parts.push(data));
    request.on('end', () => calls.push(JSON.parse(Buffer.concat(parts))));
  });
  const start = async ({ vision = false } = {}) => {
    const runtime = await createRuntime(join(folder, 'private'), new MobileTransport());
    t.after(() => runtime.close());
    await runtime.dispatch('initialize', {
      cwd, provider: vision ? 'anthropic-compatible' : 'deepseek-official',
      model: vision ? 'fixture-vision' : 'deepseek-v4-pro', approvalRequests: true,
      ...(vision ? { inputModalities: ['text', 'image'] } : {}),
      baseURL: `http://127.0.0.1:${model.address().port}`, apiKey: 'dsh-simulator-fixture',
    });
    return runtime;
  };
  return { start, calls, folder };
}

test('imports the selected v3 branch with durable history and continues after restarting DSH', async t => {
  const { start, calls } = await openRuntime(t);
  const runtime = await start();
  const data = zip(v3Entries()).toString('base64');
  const result = await runtime.dispatch('session/import-deepseek', { data });
  assert.equal(result.format, 'v3');
  assert.equal(result.sessions.length, 1);
  const { sessionId, ...summary } = result.sessions[0];
  assert.deepEqual(summary, { title: 'Park notes', fileReferences: 1, storedImages: 0, omittedFragments: 1, status: 'imported' });
  const repeat = await runtime.dispatch('session/import-deepseek', { data });
  assert.equal(repeat.sessions[0].status, 'alreadyImported');
  assert.equal(repeat.sessions[0].sessionId, sessionId);
  const { sessions } = await runtime.dispatch('session/list', {});
  assert.equal(sessions.length, 1);
  assert.equal(sessions[0].header.createdAt, Date.parse(creationTime));
  const { events } = await runtime.dispatch('session/history', { sessionId });
  assert.equal(events.find(event => event.type === 'user/message').time, Date.parse(questionTime));
  const reply = events.find(event => event.type === 'assistant/message');
  assert.equal(reply.time, Date.parse(questionTime));
  assert.deepEqual(reply.data.message.content, [{ type: 'reasoning', text: historicThought }, { type: 'text', text: historicAnswer }]);
  const file = events.find(event => event.type === 'user/message').data.content[1];
  assert.equal(file.type, 'file');
  assert.equal(file.attachment.name, 'park.png');
  assert.equal(file.attachment.bytes, 12);
  const { archive } = await runtime.dispatch('session/export', { sessionId });
  assert.doesNotMatch(JSON.stringify(archive), /ignored-account-metadata|dsh-simulator-fixture|export_path|Unselected answer|synthetic image/);
  await runtime.close();

  const restarted = await start();
  await restarted.dispatch('session/resume', { sessionId });
  await restarted.dispatch('session/prompt', { sessionId, contentBlocks: [{ type: 'text', text: 'Which park did we discuss?' }] });
  await restarted.dispatch('session/wait', { sessionId });
  assert.equal(calls.length, 1);
  assert.match(JSON.stringify(calls[0].messages), /Green Pine/);
  assert.match(JSON.stringify(calls[0].messages), /Remember the park/);
  assert.match(JSON.stringify(calls[0].messages), /park\.png/);
});

test('restores image originals from the selected v3 branch and replays them through official DSH', async t => {
  const { start, calls } = await openRuntime(t);
  const runtime = await start();
  const conversation = v3Conversation();
  const folder = `chat_sessions/${conversation.id}_files`;
  const pngPath = `${folder}/file-1_花园.png`;
  const jpgPath = `${folder}/file-2_view.jpg`;
  const unselectedPath = `${folder}/file-3_other.png`;
  const pixels = Buffer.from([255, 128, 0, 255, 50, 5, 200, 127]);
  const png = PNG.sync.write({ width: 2, height: 1, data: pixels });
  const privateEXIF = Buffer.from('Exif\0\0synthetic private fields');
  const jpg = jpeg.encode({ width: 2, height: 1, data: pixels, exifBuffer: privateEXIF }, 95).data;
  assert.ok(jpg.includes(privateEXIF));
  const files = conversation.messages[1].fragments[1].files;
  Object.assign(files[0], { file_name: '花园.png', export_path: pngPath, file_size: png.length });
  files.push({ id: 'file-2', file_name: 'view.jpg', export_path: jpgPath, file_size: jpg.length, is_image: true },
    { ...files[0], file_name: 'Repeated.png' });
  conversation.messages.push({ id: 10, parent_id: 9, role: 'USER', inserted_at: answerTime,
    fragments: [{ type: 'FILE', files: [{ ...files[0], file_name: 'Other.png', export_path: unselectedPath }] }] });
  const data = zip({ ...v3Entries([conversation]), [pngPath]: png, [jpgPath]: jpg, [unselectedPath]: png },
    { descriptors: true }).toString('base64');

  const { sessions: [session] } = await runtime.dispatch('session/import-deepseek', { data });
  const { sessionId } = session;
  assert.equal(session.fileReferences, 3);
  assert.equal(session.storedImages, 3);
  assert.equal(calls.length, 0);
  const { events } = await runtime.dispatch('session/history', { sessionId });
  const images = events.find(event => event.type === 'user/message').data.content.slice(1);
  assert.deepEqual(images.map(image => [image.type, image.attachment.name, image.attachment.mediaType]), [
    ['image', '花园.png', 'image/png'], ['image', 'view.jpg', 'image/jpeg'], ['image', 'Repeated.png', 'image/png'],
  ]);
  const [pngRef, jpgRef, repeated] = images.map(image => image.attachment.attachmentId);
  assert.equal(repeated, pngRef);
  assert.doesNotMatch(JSON.stringify(events), /synthetic private fields|export_path|file-1_|Unselected answer|Other\.png/);
  const { archive } = await runtime.dispatch('session/export', { sessionId });
  assert.equal(archive.version, 2);
  assert.equal(archive.images.length, 2);
  const bytes = id => Buffer.from(archive.images.find(image => image.attachmentId === id).data, 'base64');
  assert.deepEqual(PNG.sync.read(bytes(pngRef)).data, pixels);
  assert.equal(jpeg.decode(bytes(jpgRef)).width, 2);
  assert.equal(bytes(jpgRef).includes(privateEXIF), false);

  const { sessions: [repeat] } = await runtime.dispatch('session/import-deepseek', { data });
  assert.equal(repeat.sessionId, sessionId);
  assert.equal(repeat.status, 'alreadyImported');
  assert.equal(repeat.storedImages, 0);
  await runtime.dispatch('session/resume', { sessionId });
  await runtime.dispatch('session/prompt', { sessionId, contentBlocks: [{ type: 'text', text: 'Remember the park.' }] });
  await runtime.dispatch('session/wait', { sessionId });
  assert.equal(calls.length, 1);
  assert.match(JSON.stringify(calls[0].messages), /image omitted because this model accepts text only/);
  assert.doesNotMatch(JSON.stringify(calls[0].messages), /"type":"image"/);
  await runtime.close();

  const restarted = await start({ vision: true });
  await restarted.dispatch('session/resume', { sessionId });
  await restarted.dispatch('session/prompt', { sessionId, contentBlocks: [{ type: 'text', text: 'Verify image history after restart' }] });
  await restarted.dispatch('session/wait', { sessionId });
  assert.equal(calls.length, 2);
  const sent = calls[1].messages.flatMap(message => message.content).filter(block => block?.type === 'image');
  assert.deepEqual(sent.map(block => block.source.media_type), ['image/png', 'image/jpeg', 'image/png']);
  assert.deepEqual(PNG.sync.read(Buffer.from(sent[0].source.data, 'base64')).data, pixels);
  assert.equal(sent[0].source.data, sent[2].source.data);
  assert.match(JSON.stringify((await restarted.dispatch('session/history', { sessionId })).events), /Saved image received/);
});

test('keeps file cards for unsupported and untrusted image entries without extracting them', async t => {
  const { start } = await openRuntime(t);
  const runtime = await start();
  const conversation = v3Conversation();
  const folder = `chat_sessions/${conversation.id}_files`;
  const png = PNG.sync.write({ width: 1, height: 1, data: Buffer.from([100, 50, 1, 255]) });
  const files = [
    { path: `${folder}/damaged.png`, data: png, corrupt: true },
    { path: `${folder}/link.png`, data: png, symlink: true },
    { path: `${folder}/large.png`, data: Buffer.alloc(2 * 1024 * 1024 + 1) },
    { path: `${folder}/file.gif`, data: 'GIF89a' },
    { path: `${folder}/file.pdf`, data: png, image: false },
    { path: `${folder}/missing.png` },
    { path: `${folder}/nested/ref.png`, data: png },
    { path: 'chat_sessions/other_files/foreign.png', data: png },
    { path: `${folder}/../other_files/outside.png` },
    { path: 'https://example.invalid/image.png' },
  ];
  conversation.messages[1].fragments[1].files = files.map(({ path, data, image = true }, index) => ({
    id: `file-${index}`, file_name: `Reference ${index}`, export_path: path, file_size: data?.length ?? 0, is_image: image,
  }));
  const entries = Object.fromEntries(files.filter(file => file.data).map(({ path, data }) => [path, data]));
  const data = zip({ ...v3Entries([conversation]), ...entries }, {
    corrupt: new Set(files.filter(file => file.corrupt).map(file => file.path)),
    symlinks: new Set(files.filter(file => file.symlink).map(file => file.path)),
  }).toString('base64');
  const { sessions: [session] } = await runtime.dispatch('session/import-deepseek', { data });
  assert.equal(session.storedImages, 0);
  assert.equal(session.fileReferences, files.length);
  const { archive } = await runtime.dispatch('session/export', { sessionId: session.sessionId });
  assert.equal(archive.version, 1);
  assert.deepEqual(archive.events.find(event => event.type === 'user/message').data.content.slice(1).map(block => block.type),
    files.map(() => 'file'));
  assert.doesNotMatch(JSON.stringify(archive), /export_path|example\.invalid|foreign\.png/);
});

test('previews and imports only approved alternate v3 leaves, deduplicating shared images and replaying distinct branches', async t => {
  const { start, calls, folder } = await openRuntime(t);
  const runtime = await start({ vision: true });
  const conversation = v3Conversation();
  const png = PNG.sync.write({ width: 1, height: 1, data: Buffer.from([100, 50, 1, 255]) });
  const image = conversation.messages[1].fragments[1].files[0];
  const rejectedTitle = 'A different first question.';
  conversation.messages.push(
    { id: 4, parent_id: 3, role: 'ASSISTANT', inserted_at: answerTime,
      fragments: [{ type: 'RESPONSE', content: 'A continuation reached from the original current node.' }] },
    { id: 3, parent_id: 2, role: 'USER', inserted_at: questionTime,
      fragments: [{ type: 'REQUEST', content: 'Continue the selected answer one more turn.' }] },
    { id: 11, parent_id: 10, role: 'ASSISTANT', inserted_at: answerTime,
      fragments: [{ type: 'RESPONSE', content: 'A reply to an edited root.' }] },
    { id: 10, parent_id: null, role: 'USER', inserted_at: questionTime,
      fragments: [{ type: 'REQUEST', content: rejectedTitle }] },
  );
  const entries = { ...v3Entries([conversation]), [image.export_path]: png };
  const data = zip(entries, { descriptors: true }).toString('base64');
  const preview = await runtime.dispatch('session/preview-deepseek-branches', { data });
  assert.match(preview.sourceDigest, /^[a-f0-9]{64}$/);
  const [{ conversationId, currentMessageId, branches }] = preview.conversations;
  assert.equal(conversationId, conversation.id);
  assert.equal(currentMessageId, 2);
  assert.deepEqual(branches.map(branch => [branch.endMessageId, branch.excerpt]), [
    [4, 'A continuation reached from the original current node.'], [9, 'Unselected answer.'], [11, 'A reply to an edited root.'],
  ]);
  assert.doesNotMatch(JSON.stringify(preview), /account_api_key|export_path|Remember the park|Other\.png/);
  assert.deepEqual((await runtime.dispatch('session/list', {})).sessions, []);
  const selections = [9, 4].map(endMessageId => ({ conversationId, endMessageId }));
  const request = { data, sourceDigest: preview.sourceDigest, selections };
  const { sessions: [sibling, continued] } = await runtime.dispatch('session/import-deepseek-branches', request);
  assert.deepEqual([sibling.branch, continued.branch], selections);
  assert.notEqual(sibling.sessionId, continued.sessionId);
  assert.match(sibling.sessionId, /^deepseek-branch-[0-9a-f]{64}$/);
  assert.equal(sibling.title, 'Park notes · #9');
  assert.equal(sibling.storedImages, 1);
  assert.equal(continued.storedImages, 1);
  const { archive: siblingArchive } = await runtime.dispatch('session/export', { sessionId: sibling.sessionId });
  const { archive: continuedArchive } = await runtime.dispatch('session/export', { sessionId: continued.sessionId });
  assert.deepEqual(siblingArchive.images, continuedArchive.images);
  assert.equal((await readdir(join(folder, 'private', 'attachments', 'images'))).length, 1);
  assert.doesNotMatch(JSON.stringify(siblingArchive), /Green Pine|edited root|continuation reached/);
  assert.match(JSON.stringify(continuedArchive), /Green Pine/);
  assert.match(JSON.stringify(continuedArchive), /Continue the selected answer/);
  assert.doesNotMatch(JSON.stringify(continuedArchive), /Unselected answer|edited root/);

  // Repacking a valid archive changes its preview digest without changing the selected branch identities.
  const repacked = zip(entries).toString('base64');
  const repackedPreview = await runtime.dispatch('session/preview-deepseek-branches', { data: repacked });
  assert.notEqual(repackedPreview.sourceDigest, preview.sourceDigest);
  const { sessions: repeats } = await runtime.dispatch('session/import-deepseek-branches', {
    data: repacked, sourceDigest: repackedPreview.sourceDigest, selections: selections.toReversed(),
  });
  assert.deepEqual(repeats.map(item => [item.sessionId, item.status, item.storedImages]),
    [[continued.sessionId, 'alreadyImported', 0], [sibling.sessionId, 'alreadyImported', 0]]);
  const { sessions: [current] } = await runtime.dispatch('session/import-deepseek', { data });
  assert.match(current.sessionId, /^deepseek-[0-9a-f]{64}$/);
  assert.equal(current.title, 'Park notes');
  const { events } = await runtime.dispatch('session/history', { sessionId: current.sessionId });
  assert.match(JSON.stringify(events), /Green Pine/);
  assert.doesNotMatch(JSON.stringify(events), /Unselected answer|continuation reached|edited root/);
  const reparented = structuredClone(conversation);
  // The same terminal number now identifies a different ordered path from another edited root.
  reparented.messages.push({ id: 5, parent_id: null, role: 'USER', inserted_at: questionTime,
    fragments: [{ type: 'REQUEST', content: 'A newly edited first question.' }] });
  reparented.messages[0].parent_id = 5;
  const changedData = zip(v3Entries([reparented])).toString('base64');
  const changedPreview = await runtime.dispatch('session/preview-deepseek-branches', { data: changedData });
  const { sessions: [changed] } = await runtime.dispatch('session/import-deepseek-branches', {
    data: changedData, sourceDigest: changedPreview.sourceDigest, selections: [selections[0]],
  });
  assert.notEqual(changed.sessionId, sibling.sessionId);
  const { archive: changedArchive } = await runtime.dispatch('session/export', { sessionId: changed.sessionId });
  assert.match(JSON.stringify(changedArchive), /A newly edited first question/);
  assert.doesNotMatch(JSON.stringify(changedArchive), /Remember the park/);
  assert.equal(calls.length, 0);
  await runtime.close();

  const restarted = await start({ vision: true });
  for (const { sessionId } of [sibling, continued]) {
    await restarted.dispatch('session/resume', { sessionId });
    await restarted.dispatch('session/prompt', { sessionId, contentBlocks: [{ type: 'text', text: 'Verify image history after restart' }] });
    await restarted.dispatch('session/wait', { sessionId });
  }
  assert.equal(calls.length, 2);
  assert.match(JSON.stringify(calls[0].messages), /Unselected answer/);
  assert.doesNotMatch(JSON.stringify(calls[0].messages), /Green Pine/);
  assert.match(JSON.stringify(calls[1].messages), /Green Pine/);
  assert.match(JSON.stringify(calls[1].messages), /continuation reached/);
  assert.doesNotMatch(JSON.stringify(calls[1].messages), /Unselected answer/);
  for (const call of calls) {
    const sent = call.messages.flatMap(message => message.content).find(block => block?.type === 'image');
    assert.deepEqual(PNG.sync.read(Buffer.from(sent.source.data, 'base64')).data, PNG.sync.read(png).data);
  }
});

test('rejects stale, ambiguous and invalid branch selections before session publication', async t => {
  const { start } = await openRuntime(t);
  const runtime = await start();
  const conversation = v3Conversation();
  const entries = v3Entries([conversation]);
  const data = zip(entries).toString('base64');
  const { sourceDigest } = await runtime.dispatch('session/preview-deepseek-branches', { data });
  const valid = { conversationId: conversation.id, endMessageId: 9 };
  const select = (selections, extra = {}) => runtime.dispatch('session/import-deepseek-branches', { data, sourceDigest, selections, ...extra });
  await assert.rejects(select([valid], { data: zip(entries, { descriptors: true }).toString('base64') }), /changed after branch preview/);
  await assert.rejects(select([]), /Choose 1 to 32/);
  await assert.rejects(select(Array.from({ length: 33 }, () => valid)), /Choose 1 to 32/);
  await assert.rejects(select([valid, valid]), /Duplicate DeepSeek branch/);
  await assert.rejects(select([valid, { ...valid, conversationId: '../outside' }]), /Invalid DeepSeek conversation identity/);
  await assert.rejects(select([valid, { ...valid, endMessageId: '9' }]), /Invalid DeepSeek message identity/);
  await assert.rejects(select([valid, { ...valid, endMessageId: 2 }]), /not an alternate leaf/);
  await assert.rejects(select([valid, { ...valid, endMessageId: 1 }]), /not an alternate leaf/);
  await assert.rejects(select([valid, { ...valid, endMessageId: 99 }]), /not an alternate leaf/);
  const legacy = Buffer.from(JSON.stringify([legacyConversation()])).toString('base64');
  await assert.rejects(select([valid], { data: legacy }), /requires a DeepSeek v3 ZIP/);
  await assert.rejects(runtime.dispatch('session/preview-deepseek-branches', { data: legacy }), /requires a DeepSeek v3 ZIP/);
  for (const invalid of [
    { parent_id: 2 }, { parent_id: 9, role: 'USER' }, { parent_id: null, role: 'ASSISTANT' },
  ]) {
    const malformed = structuredClone(conversation);
    Object.assign(malformed.messages[0], invalid);
    await assert.rejects(runtime.dispatch('session/preview-deepseek-branches', {
      data: zip(v3Entries([malformed])).toString('base64'),
    }), /branch parent order or role|cycle/);
  }
  assert.deepEqual((await runtime.dispatch('session/list', {})).sessions, []);
});

test('caps expansion of shared branch ancestors before writing any session', async t => {
  const { start } = await openRuntime(t);
  const runtime = await start();
  for (const { length, leaves, content, error } of [
    { length: 628, leaves: 32, content: 'Shared message', error: /20000 expanded message nodes/ },
    { length: 2, leaves: 5, content: 'a'.repeat(3 * 1024 * 1024), error: /12 MiB of expanded content/ },
  ]) {
    const messages = Array.from({ length }, (_, index) => ({
      id: index + 1, parent_id: index || null, role: index % 2 ? 'ASSISTANT' : 'USER', inserted_at: questionTime,
      fragments: [{ type: index % 2 ? 'RESPONSE' : 'REQUEST', content }],
    }));
    if (length === 2) messages[1].fragments[0].content = 'Short answer';
    for (let index = 1; index <= leaves; index++) messages.push({
      id: length + index, parent_id: length, role: 'USER', inserted_at: questionTime,
      fragments: [{ type: 'REQUEST', content: 'An alternate follow-up.' }],
    });
    const conversation = { id: 'wide-tree', title: 'Shared ancestry', inserted_at: creationTime, current_message_id: length, messages };
    const data = zip(v3Entries([conversation])).toString('base64');
    const { sourceDigest, conversations: [{ branches }] } = await runtime.dispatch('session/preview-deepseek-branches', { data });
    const selections = branches.map(({ endMessageId }) => ({ conversationId: conversation.id, endMessageId }));
    await assert.rejects(runtime.dispatch('session/import-deepseek-branches', { data, sourceDigest, selections }), error);
    assert.deepEqual((await runtime.dispatch('session/list', {})).sessions, []);
  }
});

test('imports legacy conversations.json and deduplicates the equivalent legacy ZIP', async t => {
  const { start } = await openRuntime(t);
  const runtime = await start();
  const plain = JSON.stringify([legacyConversation()]);
  const value = await runtime.dispatch('session/import-deepseek', { data: Buffer.from(plain).toString('base64') });
  assert.equal(value.format, 'legacy');
  const { sessionId } = value.sessions[0];
  const { events } = await runtime.dispatch('session/history', { sessionId });
  assert.deepEqual(events.find(event => event.type === 'assistant/message').data.message.content.map(block => block.text),
    [historicThought, historicAnswer]);
  assert.equal(events.find(event => event.type === 'session/title').data.title, '旧版记录');
  const importedZip = await runtime.dispatch('session/import-deepseek', { data: zip({ 'conversations.json': plain }).toString('base64') });
  assert.equal(importedZip.format, 'legacy');
  assert.equal(importedZip.sessions[0].sessionId, sessionId);
  assert.equal(importedZip.sessions[0].status, 'alreadyImported');
});

test('rejects malformed data, unsafe ZIPs and cyclic conversations before publishing sessions', async () => {
  const store = { async stat() {}, async import() { assert.fail('Invalid export wrote a session'); } };
  const ingest = data => importDeepSeekHistory(data.toString('base64'), '/workspace', store);
  const cyclic = v3Conversation('cycle');
  cyclic.messages[1].parent_id = 2;
  await assert.rejects(ingest(zip(v3Entries([v3Conversation(), cyclic]))), /cycle/);
  await assert.rejects(ingest(zip({ ...v3Entries(), '../external.json': '{}' })), /ZIP/);
  await assert.rejects(ingest(zip({ ...v3Entries(), 'manifest.json': '{"export_format_version":4}' })), /Unsupported/);
  await assert.rejects(ingest(zip({ ...v3Entries(), 'manifest.json': ' '.repeat(4 * 1024 * 1024 + 1) })), /4 MiB/);
  await assert.rejects(ingest(Buffer.from('{bad JSON}')), /Invalid UTF-8 JSON/);
  await assert.rejects(importDeepSeekHistory('aaaa====', '/workspace', store), /encoding/);
});

test('a concurrent import cannot race the same persistence store', async () => {
  const entered = Promise.withResolvers();
  const release = Promise.withResolvers();
  let writes = 0;
  const store = {
    async stat() {
      entered.resolve();
      await release.promise;
    },
    async import() { writes += 1; },
  };
  const data = Buffer.from(JSON.stringify([legacyConversation()])).toString('base64');
  const first = importDeepSeekHistory(data, '/workspace', store);
  await entered.promise;
  try {
    await assert.rejects(importDeepSeekHistory(data, '/workspace', store), /already running/);
  } finally {
    release.resolve();
    await first;
  }
  assert.equal(writes, 1);
});
