import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';

const model = 'photo-album-fixture';

function send(response, delta, finishReason) {
  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  response.end(`data: ${JSON.stringify({ id: randomUUID(), object: 'chat.completion.chunk', created: 1770000000,
    model, choices: [{ index: 0, delta: { role: 'assistant', ...delta }, finish_reason: finishReason }] })}\n\ndata: [DONE]\n\n`);
}

const server = createServer(async (request, response) => {
  if (request.method !== 'POST' || request.url !== '/v1/chat/completions' ||
      request.headers.authorization !== 'Bearer local-photo-album-fixture') return response.writeHead(404).end();
  try {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const { messages, tools } = JSON.parse(Buffer.concat(chunks));
    const prefix = 'Photo fixture ';
    const value = messages.filter(message => message.role === 'user').flatMap(({ content }) =>
      typeof content === 'string' ? [content] : content.filter(block => block.type === 'text').map(block => block.text))
      .find(text => text.startsWith(prefix));
    assert.ok(value, 'Missing Photos fixture prompt');
    const { name, input } = JSON.parse(value.slice(prefix.length));
    const previous = messages.at(-1);
    if (previous?.role === 'tool') {
      console.log(`verified ${name} ${input.action ?? ''}`.trim());
      send(response, { content: previous.content }, 'stop');
    } else {
      assert.ok(tools.some(tool => tool.function?.name === name), 'Missing declared Photos tool');
      send(response, { tool_calls: [{ index: 0, id: `photo-${randomUUID()}`,
        type: 'function', function: { name, arguments: JSON.stringify(input) } }] }, 'tool_calls');
    }
  } catch (error) {
    console.error(error instanceof assert.AssertionError ? error.message : error.name);
    response.writeHead(500).end();
  }
});
server.listen(0, '127.0.0.1');
await once(server, 'listening');
await writeFile(process.argv[2], String(server.address().port));
