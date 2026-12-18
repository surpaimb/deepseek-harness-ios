import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdir, mkdtemp, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { createRuntime } from '../runtime.mjs';

const key = 'test-provider-key';
const chatModel = 'test-compatible-model';
const sessionId = 'model-fixture';

const cases = [
  {
    provider: 'openai-compatible',
    path: '/v1/chat/completions',
    endpointSuffix: '/v1',
    header: 'authorization',
    apiKey: `Bearer ${key}`,
    output: 'OpenAI stream',
    response: [
      { id: 'chatcmpl-dsh', object: 'chat.completion.chunk', created: 1, model: chatModel,
        choices: [{ index: 0, delta: { role: 'assistant', content: 'OpenAI ' }, finish_reason: null }] },
      { id: 'chatcmpl-dsh', object: 'chat.completion.chunk', created: 1, model: chatModel,
        choices: [{ index: 0, delta: { content: 'stream' }, finish_reason: 'stop' }] },
    ],
    done: true,
  },
  {
    provider: 'anthropic-compatible',
    path: '/v1/messages',
    header: 'x-api-key',
    apiKey: key,
    output: 'Anthropic stream',
    response: [
      { type: 'message_start', message: { id: 'msg-dsh', type: 'message', role: 'assistant', model: chatModel,
        content: [], stop_reason: null, stop_sequence: null, usage: { input_tokens: 2, output_tokens: 0 } } },
      { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } },
      { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'Anthropic ' } },
      { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'stream' } },
      { type: 'content_block_stop', index: 0 },
      { type: 'message_delta', delta: { stop_reason: 'end_turn', stop_sequence: null }, usage: { output_tokens: 2 } },
      { type: 'message_stop' },
    ],
    namedEvents: true,
  },
  {
    provider: 'gemini-compatible',
    path: `/v1beta/models/${chatModel}:streamGenerateContent`,
    endpointSuffix: '/v1beta',
    header: 'x-goog-api-key',
    apiKey: key,
    output: 'Gemini stream',
    response: [
      { candidates: [{ index: 0, content: { role: 'model', parts: [{ text: 'Gemini ' }] } }] },
      { candidates: [{ index: 0, content: { role: 'model', parts: [{ text: 'stream' }] }, finishReason: 'STOP' }],
        usageMetadata: { promptTokenCount: 2, candidatesTokenCount: 2, totalTokenCount: 4 } },
    ],
  },
];

for (const fixture of cases) {
  test(`official DSH adapter streams ${fixture.provider}`, { timeout: 12_000 }, async t => {
    const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-provider-'));
    const workspace = join(directory, 'workspace');
    const state = join(directory, 'state');
    await mkdir(workspace);
    await mkdir(state);
    const calls = [];
    const server = createServer(async (request, response) => {
      for await (const _ of request) { /* Drain the SDK request. */ }
      calls.push({
        method: request.method,
        path: request.url.split('?')[0],
        key: request.headers[fixture.header],
      });
      response.writeHead(200, { 'Content-Type': 'text/event-stream' });
      for (const event of fixture.response) {
        if (fixture.namedEvents) response.write(`event: ${event.type}\n`);
        response.write(`data: ${JSON.stringify(event)}\n\n`);
      }
      response.end(fixture.done ? 'data: [DONE]\n\n' : undefined);
    });
    const listening = once(server, 'listening');
    server.listen(0, '127.0.0.1');
    await listening;
    const packets = [];
    const runtime = await createRuntime(state, {
      notify(method, params) { packets.push({ method, params }); },
      request() { throw new Error('Provider fixtures only produce text'); },
    });
    t.after(async () => {
      await runtime.close();
      server.closeAllConnections();
      server.close();
      await rm(directory, { recursive: true, force: true });
    });
    await runtime.dispatch('initialize', {
      cwd: workspace, provider: fixture.provider, model: chatModel, apiKey: key,
      baseURL: `http://127.0.0.1:${server.address().port}${fixture.endpointSuffix ?? ''}`,
      approvalRequests: true,
    });
    await runtime.dispatch('session/prompt', {
      sessionId, contentBlocks: [{ type: 'text', text: 'Stream a response.' }],
    });
    await runtime.dispatch('session/wait', { sessionId });
    const chunks = packets
      .filter(packet => packet.method === 'session.assistant-stream')
      .map(packet => packet.params.frame.chunk)
      .filter(chunk => chunk?.type === 'text-delta');
    assert.deepEqual(calls, [{ method: 'POST', path: fixture.path, key: fixture.apiKey }]);
    assert.equal(chunks.map(chunk => chunk.text).join(''), fixture.output, JSON.stringify(packets.slice(-3)));
    assert.ok(chunks.length >= 2);
  });
}
