import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';

const pending = new Map();
const final = new Set();

function stream(response, delta, finish_reason) {
  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  response.end(`data: ${JSON.stringify({
    id: randomUUID(), object: 'chat.completion.chunk', created: 1770000000, model: 'multiwindow-fixture',
    choices: [{ index: 0, delta: { role: 'assistant', ...delta }, finish_reason }],
  })}\n\ndata: [DONE]\n\n`);
}

const server = createServer(async (request, response) => {
  try {
    if (request.method !== 'POST' || request.url !== '/v1/chat/completions' ||
        request.headers.authorization !== 'Bearer local-window-fixture') {
      response.writeHead(404).end();
      return;
    }
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const { messages, tools } = JSON.parse(Buffer.concat(chunks));
    const users = messages.filter(message => message.role === 'user');
    const labels = users
      .flatMap(message => [...JSON.stringify(message.content).matchAll(/window fixture ([AB])/g)])
      .map(match => match[1]);
    if (labels.length === 0) {
      const input = users.at(-1)?.content;
      const text = typeof input === 'string' ? input : input?.map(part => part.text).join('');
      stream(response, { content: text || 'Send a message to test this window.' }, 'stop');
      return;
    }
    if (labels.length !== 1) throw new Error('Expected exactly one window marker in session history');
    const [label] = labels;
    const result = messages.at(-1);
    if (result?.role === 'tool') {
      if (final.has(label)) throw new Error(`Duplicate final request for ${label}`);
      const output = String(result.content);
      if (output.includes('echo:A') !== (label === 'A') || output.includes('echo:B')) {
        throw new Error(`Unexpected or cross-session tool output for ${label}`);
      }
      final.add(label);
      stream(response, { content: label === 'A' ? 'scene A approved' : 'scene B declined' }, 'stop');
      console.log(`Verified independent result for session ${label}`);
      return;
    }
    if (!tools?.some(tool => tool.function?.name === 'host_scene_echo') || pending.has(label)) {
      throw new Error(`Missing host tool or duplicate request for ${label}`);
    }
    pending.set(label, response);
    if (pending.size === 2) {
      console.log('Both initial session requests were pending before either response');
      for (const [marker, waiting] of pending) {
        stream(waiting, { tool_calls: [{
          index: 0, id: `window-tool-${marker}`, type: 'function',
          function: { name: 'host_scene_echo', arguments: JSON.stringify({ marker }) },
        }] }, 'tool_calls');
      }
    }
  } catch (error) {
    console.error(error.message);
    response.writeHead(500).end();
  }
});

server.listen(Number(process.argv[3] ?? 0), '127.0.0.1');
await once(server, 'listening');
await writeFile(process.argv[2], String(server.address().port));
