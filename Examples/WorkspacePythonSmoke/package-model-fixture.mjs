import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';

const name = 'host_workspace_python_script';
const model = 'workspace-python-package-fixture';

function send(response, delta, finish_reason) {
  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  response.end(`data: ${JSON.stringify({ id: randomUUID(), object: 'chat.completion.chunk', created: 1770000000,
    model, choices: [{ index: 0, delta: { role: 'assistant', ...delta }, finish_reason }] })}\n\ndata: [DONE]\n\n`);
}

const server = createServer(async (request, response) => {
  if (request.method !== 'POST' || request.url !== '/v1/chat/completions' ||
      request.headers.authorization !== 'Bearer local-python-package-fixture') return response.writeHead(404).end();
  try {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const { messages, tools } = JSON.parse(Buffer.concat(chunks));
    const userInputs = messages.filter(message => message.role === 'user').map(message => JSON.stringify(message.content));
    const scenario = ['approved', 'denied'].find(value => userInputs.some(text => text.includes(`workspace package fixture ${value}`)));
    assert.ok(scenario);
    const reply = messages.at(-1);
    if (reply?.role === 'tool') {
      if (scenario === 'approved') {
        const result = JSON.parse(reply.content);
        assert.equal(result.exitCode, 0);
        assert.equal(result.stdout, '3.11 xn--fsqu00a.xn--0zwm56d\n0.2.14 4\nidna read-only\nwcwidth read-only\n');
      } else {
        assert.doesNotMatch(reply.content, /"stdout"|xn--fsqu00a/u);
      }
      console.log(`verified ${scenario}`);
      send(response, { content: `verified ${scenario}` }, 'stop');
    } else {
      assert.ok(tools.some(tool => tool.function?.name === name));
      send(response, { tool_calls: [{ index: 0, id: `workspace-wheel-${scenario}`, type: 'function',
        function: { name, arguments: JSON.stringify({ path: 'convert.py', stdin: '例子.测试' }) } }] }, 'tool_calls');
    }
  } catch (error) {
    console.error(error.message);
    response.writeHead(500).end();
  }
});
server.listen(0, '127.0.0.1');
await once(server, 'listening');
await writeFile(process.argv[2], String(server.address().port));
